#!/usr/bin/env python3
"""
Build a slim search index for the Biocondor website.

Reads the package cache and writes a trimmed-down
``docs/bioconda_cache/search-index.json`` containing only the fields the search
page (``index.html``) actually needs:

    name, summary, latest_version, platforms

The input may be EITHER:
  * a directory of per-package JSON files (the output of getBiocondaCache.py) -
    this is the default, so the index is built straight from the cache with no
    aggregate file required; or
  * a single aggregated JSON array (e.g. the legacy ``bioconda.json``).

This does NOT re-fetch anything: it is a pure local derivation from files you
already have, so it never asks you to redo an earlier step.

Usage:
    python scripts/make-search-index.py
    python scripts/make-search-index.py -i docs/bioconda_cache
    python scripts/make-search-index.py -i path/to/bioconda.json -o out.json
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

# Repo root = parent of this script's directory (scripts/..)
REPO_ROOT = Path(__file__).resolve().parent.parent
CACHE_DIR = REPO_ROOT / "docs" / "bioconda_cache"
DEFAULT_INPUT = CACHE_DIR  # a directory of per-package JSON files
DEFAULT_OUTPUT = CACHE_DIR / "search-index.json"
DEFAULT_RECIPES = REPO_ROOT / "bioconda-recipes" / "recipes"
DEFAULT_STALE = CACHE_DIR / "stale-packages.json"
# Per-package files that are outputs, not packages, and must not be indexed.
EXCLUDED_STEMS = {"bioconda", "search-index", "stale-packages"}


def write_json(path: Path, obj) -> None:
    """Atomically write *obj* as compact JSON to *path*."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    with tmp.open("w", encoding="utf-8") as fh:
        json.dump(obj, fh, ensure_ascii=False, separators=(",", ":"))
    os.replace(tmp, path)


def live_recipe_names(recipes_dir: Path) -> set[str] | None:
    """Names of recipes currently in bioconda-recipes, or None if unavailable."""
    if not recipes_dir.is_dir():
        return None
    return {p.name for p in recipes_dir.iterdir() if p.is_dir()}


def platforms_of(pkg: dict) -> list[str]:
    """Return a sorted list of platform strings for a package.

    The aggregate records carry ``platforms`` as a dict {platform: version};
    per-package records use ``conda_platforms`` as a list. Support both.
    """
    plat = pkg.get("platforms")
    if isinstance(plat, dict):
        return sorted(plat.keys())
    cplat = pkg.get("conda_platforms")
    if isinstance(cplat, list):
        return sorted(cplat)
    return []


def slim_record(pkg: dict) -> dict:
    return {
        "name": pkg.get("name"),
        "summary": pkg.get("summary") or "",
        "latest_version": pkg.get("latest_version"),
        "platforms": platforms_of(pkg),
    }


def records_from_dir(directory: Path):
    """Yield package dicts from a directory of per-package JSON files."""
    read = 0
    bad = 0
    for path in sorted(directory.glob("*.json")):
        if path.stem in EXCLUDED_STEMS:
            continue
        try:
            with path.open(encoding="utf-8") as fh:
                yield json.load(fh)
            read += 1
        except (ValueError, OSError) as exc:
            bad += 1
            print(f"WARN: skipping unreadable {path.name}: {exc}", file=sys.stderr)
    print(f"Read {read} package files from {directory}"
          + (f" ({bad} skipped)" if bad else ""))


def records_from_file(path: Path):
    """Yield package dicts from a single aggregated JSON array."""
    with path.open(encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, list):
        raise ValueError(f"expected a JSON array in {path}, got {type(data).__name__}")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-i", "--input", type=Path, default=DEFAULT_INPUT,
                        help=f"Per-package cache dir OR aggregate JSON (default: {DEFAULT_INPUT})")
    parser.add_argument("-o", "--output", type=Path, default=DEFAULT_OUTPUT,
                        help=f"Slim index to write (default: {DEFAULT_OUTPUT})")
    parser.add_argument("-r", "--recipes-dir", type=Path, default=DEFAULT_RECIPES,
                        help=f"Live bioconda recipes dir, for stale marking (default: {DEFAULT_RECIPES})")
    parser.add_argument("--stale-output", type=Path, default=DEFAULT_STALE,
                        help=f"List of stale package names to write (default: {DEFAULT_STALE})")
    parser.add_argument("--no-stale", action="store_true",
                        help="Skip stale marking even if a recipes dir is present")
    args = parser.parse_args(argv)

    if not args.input.exists():
        print(f"ERROR: input not found: {args.input}", file=sys.stderr)
        return 1

    try:
        source = records_from_dir(args.input) if args.input.is_dir() \
            else records_from_file(args.input)
        index = [slim_record(pkg) for pkg in source if pkg.get("name")]
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    # Stable, name-sorted output keeps diffs small between runs.
    index.sort(key=lambda r: r["name"].lower())

    # Mark packages that are cached but no longer in bioconda-recipes as stale.
    stale_names = []
    live = None if args.no_stale else live_recipe_names(args.recipes_dir)
    if live is not None:
        for r in index:
            if r["name"] not in live:
                r["stale"] = True
                stale_names.append(r["name"])
        print(f"Marked {len(stale_names)} stale packages "
              f"(cached but not in {args.recipes_dir})")
    else:
        print(f"No recipes dir at {args.recipes_dir}: skipping stale marking.")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    write_json(args.output, index)
    out_mb = os.path.getsize(args.output) / 1e6
    print(f"Wrote {len(index)} packages to {args.output} ({out_mb:.1f} MB)")

    # Always write the stale list (empty when nothing stale / no recipes dir) so
    # package.html has a stable file to fetch.
    write_json(args.stale_output, stale_names)
    print(f"Wrote {len(stale_names)} stale names to {args.stale_output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
