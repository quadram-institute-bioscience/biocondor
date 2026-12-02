#!/usr/bin/env python
# -*- coding: utf-8 -*-

"""
Generate a bioconda cache: one JSON file per package in the bioconda channel.

For every recipe directory in the bioconda-recipes repo it fetches the package
metadata from the Anaconda API and stores it as ``<output>/<recipe>.json``.

Improvements over the original:
  * concurrent downloads (``--jobs``) with a shared, retrying HTTP session;
  * ``--refresh`` / ``--refresh-days`` to re-download stale packages (the
    default still skips packages already cached, so a plain re-run is a cheap
    incremental top-up);
  * atomic writes (temp file + rename) so an interrupted or failed download
    never corrupts or clobbers an existing good file;
  * optional GitHub token (``--github-token`` or ``$GITHUB_TOKEN``) for the
    single recipe-listing call;
  * a run summary (downloaded / skipped / failed).
"""

import os
import sys
import json
import time
import argparse
import logging
from concurrent.futures import ThreadPoolExecutor, as_completed

import requests
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry
from rich.console import Console
from rich.progress import Progress, BarColumn, TextColumn, TimeRemainingColumn, MofNCompleteColumn

GITHUB_TREE_URL = "https://api.github.com/repos/bioconda/bioconda-recipes/git/trees/master?recursive=1"
ANACONDA_PKG_URL = "https://api.anaconda.org/package/bioconda/{recipe}"


def build_session(retries=5, backoff=0.5):
    """An HTTP session with connection pooling and retry/backoff."""
    session = requests.Session()
    retry = Retry(
        total=retries,
        backoff_factor=backoff,
        status_forcelist=(429, 500, 502, 503, 504),
        allowed_methods=frozenset(["GET"]),
        respect_retry_after_header=True,
        raise_on_status=False,
    )
    adapter = HTTPAdapter(max_retries=retry, pool_connections=32, pool_maxsize=32)
    session.mount("https://", adapter)
    session.mount("http://", adapter)
    session.headers.update({"User-Agent": "biocondor-cache/2.0"})
    return session


def get_json(session, uri, timeout=30):
    """GET *uri* and return parsed JSON, or None on any failure."""
    try:
        response = session.get(uri, timeout=timeout)
    except requests.RequestException as exc:
        logging.error("Request failed for %s: %s", uri, exc)
        return None
    if response.status_code == 200:
        logging.info("Downloaded JSON from: %s", uri)
        try:
            return response.json()
        except ValueError as exc:
            logging.error("Invalid JSON from %s: %s", uri, exc)
            return None
    logging.error("Error downloading %s: HTTP %s", uri, response.status_code)
    return None


def get_recipe_dirs(tree, subdir="recipes"):
    """Top-level directory names directly under *subdir* in a git tree listing."""
    dirs = []
    for entry in tree.get("tree", []):
        if entry["type"] == "tree" and entry["path"].startswith(subdir + "/"):
            parts = entry["path"].split("/")
            if len(parts) == 2:
                dirs.append(parts[1])
    return dirs


def valid_json_file(path):
    try:
        with open(path) as fh:
            json.load(fh)
        return True
    except (ValueError, IOError):
        return False


def needs_download(path, refresh, refresh_secs):
    """Decide whether *path* should be (re)downloaded."""
    if not valid_json_file(path):
        return True          # missing or corrupt -> always fetch
    if refresh:
        return True          # force re-download of everything
    if refresh_secs is not None:
        age = time.time() - os.path.getmtime(path)
        return age > refresh_secs
    return False             # already cached and fresh -> skip


def download_recipe(session, recipe, output_dir):
    """Fetch one recipe and write it atomically. Returns (recipe, status)."""
    data = get_json(session, ANACONDA_PKG_URL.format(recipe=recipe))
    if data is None:
        return recipe, "failed"   # keep any existing file untouched
    outfile = os.path.join(output_dir, recipe + ".json")
    tmp = "{}.tmp.{}".format(outfile, os.getpid())
    try:
        with open(tmp, "w") as fh:
            json.dump(data, fh)
        os.replace(tmp, outfile)
    except OSError as exc:
        logging.error("Error writing %s: %s", outfile, exc)
        if os.path.exists(tmp):
            try:
                os.remove(tmp)
            except OSError:
                pass
        return recipe, "failed"
    return recipe, "downloaded"


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-o", "--output", default="docs/bioconda_cache",
                        help="Output directory (default: docs/bioconda_cache, the canonical cache the website serves)")
    parser.add_argument("-l", "--log", default="biocondor_cache.log", help="Log file")
    parser.add_argument("-j", "--jobs", type=int, default=12, help="Concurrent downloads (default: 12)")
    parser.add_argument("--refresh", action="store_true",
                        help="Re-download every package, even if already cached")
    parser.add_argument("--refresh-days", type=float, default=None,
                        help="Re-download packages whose cache file is older than N days")
    parser.add_argument("--github-token", default=os.environ.get("GITHUB_TOKEN"),
                        help="GitHub token for the recipe listing (or set $GITHUB_TOKEN)")
    parser.add_argument("--limit", type=int, default=None,
                        help="Only process the first N recipes (for testing)")
    parser.add_argument("--verbose", action="store_true", help="More logging")
    opts = parser.parse_args()

    console = Console()
    logging.basicConfig(filename=opts.log, filemode="w",
                        level=logging.DEBUG if opts.verbose else logging.INFO,
                        format="%(asctime)s - %(levelname)s - %(message)s")

    try:
        os.makedirs(opts.output, exist_ok=True)
    except OSError as exc:
        logging.error("Error creating output directory %s: %s", opts.output, exc)
        console.print(f"[red]Cannot create output directory {opts.output}: {exc}[/red]")
        sys.exit(1)

    session = build_session()

    # One listing call to GitHub (optionally authenticated to dodge rate limits).
    list_session = build_session()
    if opts.github_token:
        list_session.headers.update({"Authorization": f"Bearer {opts.github_token}"})
    console.print("Fetching recipe list from bioconda-recipes ...")
    tree = get_json(list_session, GITHUB_TREE_URL)
    if not tree:
        console.print("[red]Failed to fetch recipe list from GitHub.[/red]")
        sys.exit(1)
    recipes = get_recipe_dirs(tree)
    if opts.limit:
        recipes = recipes[:opts.limit]
    console.print(f"Found [bold]{len(recipes)}[/bold] recipes.")

    refresh_secs = opts.refresh_days * 86400 if opts.refresh_days is not None else None
    todo = [r for r in recipes
            if needs_download(os.path.join(opts.output, r + ".json"), opts.refresh, refresh_secs)]
    skipped = len(recipes) - len(todo)
    mode = "refresh" if opts.refresh else (f"older than {opts.refresh_days}d" if refresh_secs else "incremental")
    console.print(f"Mode: [bold]{mode}[/bold] - {len(todo)} to fetch, {skipped} already cached.")

    downloaded = failed = 0
    failures = []
    if todo:
        with Progress(
            TextColumn("[progress.description]{task.description}"),
            BarColumn(),
            MofNCompleteColumn(),
            TimeRemainingColumn(),
            console=console,
        ) as progress:
            task = progress.add_task("Downloading", total=len(todo))
            with ThreadPoolExecutor(max_workers=opts.jobs) as pool:
                futures = {pool.submit(download_recipe, session, r, opts.output): r for r in todo}
                for future in as_completed(futures):
                    _, status = future.result()
                    if status == "downloaded":
                        downloaded += 1
                    else:
                        failed += 1
                        failures.append(futures[future])
                    progress.advance(task)

    console.print(
        f"\n[green]Done.[/green] downloaded={downloaded} "
        f"skipped={skipped} failed={failed} (total recipes={len(recipes)})"
    )
    if failures:
        logging.error("Failed recipes (%d): %s", len(failures), ", ".join(sorted(failures)))
        console.print(f"[yellow]{failed} failed - see {opts.log} for the list.[/yellow]")


if __name__ == "__main__":
    main()
