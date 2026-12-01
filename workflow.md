## Initialise

```bash
mkdir -p data/{versions,binaries,downloads}
```

## Get repository

To have an updated list of "recipes". 
APIs are unreliable given the number of directories and this is realiable enough.

```bash
git clone git@github.com:bioconda/bioconda-recipes.git

#or
cd bioconda-recipes
git pull
cd -
```

### Get cache with script

Fetches one JSON file per package from the Anaconda API. Writing straight into
`docs/bioconda_cache/` means there is no separate copy step.

```bash
# Incremental: only fetch packages not already cached (fast top-up)
python scripts/getBiocondaCache.py -o docs/bioconda_cache

# Full refresh: re-download everything to pick up new versions
python scripts/getBiocondaCache.py -o docs/bioconda_cache --refresh --jobs 12

# Or only re-download files older than N days
python scripts/getBiocondaCache.py -o docs/bioconda_cache --refresh-days 30
```

Notes:
* downloads run concurrently (`--jobs`), with retry/backoff and atomic writes
  (a failed fetch keeps the existing file);
* set `GITHUB_TOKEN` (or `--github-token`) to avoid rate limits on the one-off
  recipe-listing call.

### Build the search index

The search page loads a slim index instead of the full cache. Build it from the
per-package files (no aggregate `bioconda.json` needed):

```bash
python scripts/make-search-index.py        # -> docs/bioconda_cache/search-index.json
```

This trims the cache to just `name`, `summary`, `latest_version`, `platforms`
(~2 MB vs ~20 MB), which is all `index.html` needs.

## Get package versions

```bash
./scripts/bioconda-fetch-version  \
  -s scripts/bioconda-versions  \
  -o data/versions/ bioconda-recipes/recipes/
```

## Get binaries


```bash
bash scripts/get-binaries.sh
```
---

# Website update

"./docs" is a github pages searchable website.

Requires:
* `./docs/binaries/` — per-package binary lists (`get-binaries.sh`)
* `./docs/bioconda_cache/` — per-package metadata (`getBiocondaCache.py`)
* `./docs/bioconda_cache/search-index.json` — slim search index (`make-search-index.py`)

How the pages consume the data:
* `index.html` → `bioconda_cache/search-index.json` (search only)
* `package.html` → `bioconda_cache/<package>.json` + `binaries/<package>.txt`

The legacy 19 MB aggregate `bioconda_cache/bioconda.json` is **no longer used by
the website** (only by the CLI tools `grep_conda.py` / `get_field.py`), so it no
longer needs to be rebuilt or shipped for the site to work.
