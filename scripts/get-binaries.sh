#!/bin/bash
DIR="./data/versions"
SCRIPT="./scripts/bioconda-binaries"
OUTDIR="./data/binaries"
PUBLISH_DIR="./docs/binaries"
DO_PUBLISH=1
CACHE_DIR_ARG=""
RESOLVED_CACHE_DIR=""
PLAN_FILE=""

USE_DOCKER=0
JOBS=1
DOCKER_IMAGE="${DOCKER_IMAGE:-mambaorg/micromamba:latest}"
DOCKER_PLATFORM="${DOCKER_PLATFORM:-linux/amd64}"
CONTAINER_ID=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  -docker, --docker        Run installations inside a slim micromamba Docker container
  -j, --jobs N             Number of parallel workers in -docker mode (default: $JOBS)
  --image IMAGE            Docker image to use (default: $DOCKER_IMAGE)
  --platform PLATFORM      Docker platform (default: $DOCKER_PLATFORM; empty for native)
  --dir DIR                Input directory with version .txt files (default: $DIR)
  --outdir DIR             Work directory for versioned binary lists (default: $OUTDIR)
  --publish-dir DIR        Website directory for unversioned per-package lists,
                           one <package>.txt per package from its latest version
                           (default: $PUBLISH_DIR). This is what the site serves.
  --no-publish             Only build the versioned work dir; skip the website copy
  --cache-dir DIR          Cache directory with package .json files for download sorting
                           (default: \$CACHE_DIR, ./docs/bioconda_cache, or ./biocondor_cache)
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -docker|--docker)
      USE_DOCKER=1
      shift
      ;;
    -j|--jobs)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 requires an argument" >&2; exit 1; }
      JOBS="$2"
      shift 2
      ;;
    --image)
      [[ $# -ge 2 ]] || { echo "ERROR: --image requires an argument" >&2; exit 1; }
      DOCKER_IMAGE="$2"
      shift 2
      ;;
    --platform)
      [[ $# -ge 2 ]] || { echo "ERROR: --platform requires an argument" >&2; exit 1; }
      DOCKER_PLATFORM="$2"
      shift 2
      ;;
    --dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --dir requires an argument" >&2; exit 1; }
      DIR="$2"
      shift 2
      ;;
    --outdir)
      [[ $# -ge 2 ]] || { echo "ERROR: --outdir requires an argument" >&2; exit 1; }
      OUTDIR="$2"
      shift 2
      ;;
    --cache-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --cache-dir requires an argument" >&2; exit 1; }
      CACHE_DIR_ARG="$2"
      shift 2
      ;;
    --publish-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --publish-dir requires an argument" >&2; exit 1; }
      PUBLISH_DIR="$2"
      shift 2
      ;;
    --no-publish)
      DO_PUBLISH=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: --jobs must be a positive integer (got: $JOBS)" >&2
  exit 1
fi
if [[ $JOBS -gt 1 && $USE_DOCKER -ne 1 ]]; then
  echo "ERROR: -j/--jobs > 1 requires -docker" >&2
  exit 1
fi
if [[ $JOBS -gt 1 ]] && ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: -j/--jobs > 1 requires python3 on the host" >&2
  exit 1
fi

DIR="${DIR%/}"
OUTDIR="${OUTDIR%/}"
PUBLISH_DIR="${PUBLISH_DIR%/}"

mkdir -p "$OUTDIR"
if [[ ! -e "$SCRIPT" ]]; then
  echo "ERROR: Missing single package script $SCRIPT" >&2
  exit 1
fi
if [[ ! -d "$DIR" ]]; then
  echo "ERROR: Input directory not found: $DIR" >&2
  exit 1
fi

echo "Will use files in $DIR"

# Resolve cache directory: --cache-dir -> $CACHE_DIR -> ./docs/bioconda_cache -> ./biocondor_cache
resolve_cache_dir() {
  if [[ -n "$CACHE_DIR_ARG" ]]; then
    if [[ -d "$CACHE_DIR_ARG" ]]; then
      RESOLVED_CACHE_DIR="${CACHE_DIR_ARG%/}"
      return 0
    fi
    echo "ERROR: Cache directory not found: $CACHE_DIR_ARG (falling back to alphabetical order)" >&2
    return 1
  fi
  if [[ -n "${CACHE_DIR:-}" ]]; then
    if [[ -d "$CACHE_DIR" ]]; then
      RESOLVED_CACHE_DIR="${CACHE_DIR%/}"
      return 0
    fi
    echo "ERROR: \$CACHE_DIR directory not found: $CACHE_DIR (falling back to alphabetical order)" >&2
    return 1
  fi
  if [[ -d "./docs/bioconda_cache" ]]; then
    RESOLVED_CACHE_DIR="./docs/bioconda_cache"
    return 0
  fi
  if [[ -d "./biocondor_cache" ]]; then
    RESOLVED_CACHE_DIR="./biocondor_cache"
    return 0
  fi
  echo "ERROR: No cache directory found (checked --cache-dir, \$CACHE_DIR, ./docs/bioconda_cache, ./biocondor_cache); falling back to alphabetical order" >&2
  return 1
}

# Build two-pass execution plan:
#   Round 1: latest version of every package (sorted by downloads desc, or alphabetical)
#   Round 2: older versions of every package (newest-to-oldest, same package order)
build_plan() {
  PLAN_FILE=$(mktemp "${TMPDIR:-/tmp}/get-binaries-plan.XXXXXX")

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$DIR" "$RESOLVED_CACHE_DIR" "$PLAN_FILE" <<'PYEOF'
import json
import os
import re
import sys

versions_dir, cache_dir, plan_path = sys.argv[1], sys.argv[2], sys.argv[3]

PRE_TAGS = {"dev": -4, "alpha": -3, "beta": -2, "pre": -2, "rc": -1}

def ver_key(v):
    parts = re.findall(r"\d+|[a-zA-Z]+", v)
    out = []
    for p in parts:
        if p.isdigit():
            out.append((2, int(p), ""))
        else:
            pl = p.lower()
            if pl in PRE_TAGS:
                out.append((0, PRE_TAGS[pl], pl))
            else:
                out.append((1, 0, pl))
    out.append((1, 0, ""))
    return out

def get_downloads(pkg_name):
    if not cache_dir:
        return 0, False
    jpath = os.path.join(cache_dir, f"{pkg_name}.json")
    if not os.path.isfile(jpath):
        return 0, False
    try:
        with open(jpath, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        return 0, False
    nd = data.get("ndownloads")
    if isinstance(nd, int):
        return nd, True
    total = 0
    for fobj in data.get("files") or ():
        if isinstance(fobj, dict):
            fnd = fobj.get("ndownloads")
            if isinstance(fnd, int):
                total += fnd
    return total, True

entries = []
cached_count = 0
try:
    names = sorted(f for f in os.listdir(versions_dir) if f.endswith(".txt"))
except OSError as exc:
    sys.stderr.write(f"ERROR: Cannot list {versions_dir}: {exc}\n")
    sys.exit(1)

for fname in names:
    fpath = os.path.join(versions_dir, fname)
    if not os.path.isfile(fpath):
        continue
    pkg = fname[:-4]
    vers = []
    seen = set()
    try:
        with open(fpath, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                v = line.strip()
                if v and v not in seen:
                    seen.add(v)
                    vers.append(v)
    except OSError:
        continue
    if not vers:
        continue
    vers.sort(key=ver_key, reverse=True)
    dl, has_cache = get_downloads(pkg)
    if has_cache:
        cached_count += 1
    entries.append((dl, pkg, vers))

if cache_dir:
    entries.sort(key=lambda e: (-e[0], e[1]))
    print(f"Ordered {len(entries)} packages by downloads using {cache_dir} ({cached_count} with cache JSON, {len(entries) - cached_count} without)")
else:
    entries.sort(key=lambda e: e[1])
    print(f"Ordered {len(entries)} packages alphabetically")

with open(plan_path, "w", encoding="utf-8") as out:
    # Round 1: latest version per package
    for _, pkg, vers in entries:
        out.write(f"1\t{pkg}\t{vers[0]}\n")
    # Round 2: older versions per package (newest to oldest)
    for _, pkg, vers in entries:
        for v in vers[1:]:
            out.write(f"2\t{pkg}\t{v}\n")
PYEOF
  else
    if [[ -n "$RESOLVED_CACHE_DIR" ]]; then
      echo "ERROR: python3 not found; cannot read cache JSONs, falling back to alphabetical order" >&2
    fi
    local file package ver first
    # Round 1: latest version per package (best-effort sort -r)
    for file in "$DIR"/*.txt; do
      [[ -f "$file" ]] || continue
      package=${file##*/}
      package=${package%.txt}
      ver=$(awk 'NF {print $1}' "$file" | sort -r | head -n 1)
      [[ -n "$ver" ]] && printf '1\t%s\t%s\n' "$package" "$ver" >> "$PLAN_FILE"
    done
    # Round 2: remaining versions
    for file in "$DIR"/*.txt; do
      [[ -f "$file" ]] || continue
      package=${file##*/}
      package=${package%.txt}
      first=1
      while IFS= read -r ver; do
        [[ -n "$ver" ]] || continue
        if [[ $first -eq 1 ]]; then
          first=0
          continue
        fi
        printf '2\t%s\t%s\n' "$package" "$ver" >> "$PLAN_FILE"
      done < <(awk 'NF {print $1}' "$file" | sort -r)
    done
  fi
}

# ---------------------------------------------------------------------------
# Docker setup (optional, enabled via -docker / --docker)
# Starts one slim micromamba container for the whole run and executes
# bioconda-binaries inside it with only the script (ro) and outdir mounted.
# ---------------------------------------------------------------------------
docker_setup() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: -docker requested, but 'docker' command not found in PATH" >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "ERROR: -docker requested, but Docker daemon is not reachable" >&2
    exit 1
  fi

  local script_abs outdir_abs
  script_abs="$(cd "$(dirname "$SCRIPT")" && pwd)/$(basename "$SCRIPT")"
  outdir_abs="$(cd "$OUTDIR" && pwd)"

  echo "Starting slim Docker container ($DOCKER_IMAGE${DOCKER_PLATFORM:+, platform=$DOCKER_PLATFORM})..."
  local docker_args=(
    run -d --rm
    --entrypoint ""
    -u "$(id -u):$(id -g)"
    -e MAMBA_ROOT_PREFIX=/tmp/mamba
    -e HOME=/tmp/mamba_home
    -e PATH=/tmp/py/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    -v "$script_abs:/opt/bioconda-binaries:ro"
    -v "$outdir_abs:/out"
  )
  if [[ -n "$DOCKER_PLATFORM" ]]; then
    docker_args+=(--platform "$DOCKER_PLATFORM")
  fi

  CONTAINER_ID=$(docker "${docker_args[@]}" "$DOCKER_IMAGE" sleep infinity) || {
    echo "ERROR: Failed to start Docker container ($DOCKER_IMAGE)" >&2
    exit 1
  }

  echo "Preparing container environment (${CONTAINER_ID:0:12})..."
  if ! docker exec "$CONTAINER_ID" bash -c "
    set -e
    mkdir -p /tmp/mamba /tmp/mamba_home
    i=1
    while [[ \$i -le $JOBS ]]; do
      mkdir -p \"/tmp/mamba_w\$i\" \"/tmp/mamba_home_w\$i\"
      i=\$((i + 1))
    done
    if ! command -v python3 >/dev/null 2>&1; then
      micromamba create -y -p /tmp/py -c conda-forge python
    fi
  "; then
    echo "ERROR: Failed to prepare Python/micromamba inside container" >&2
    exit 1
  fi
}

docker_cleanup() {
  if [[ -n "$CONTAINER_ID" ]]; then
    local cid="$CONTAINER_ID"
    CONTAINER_ID=""
    docker rm -f "$cid" >/dev/null 2>&1 || true
  fi
}

# ---------------------------------------------------------------------------
# Progress bar pinned to the bottom line (pure ANSI escapes, no dependencies).
# All the verbose output scrolls in the region above it.
# Disabled automatically when stdout is not a terminal (e.g. piped to a file).
# ---------------------------------------------------------------------------
USE_BAR=0
[[ -t 1 ]] && USE_BAR=1

if [[ $USE_BAR -eq 1 ]]; then
  C_GREEN=$'\033[32m'; C_RED=$'\033[31m'; C_RESET=$'\033[0m'
else
  C_GREEN=''; C_RED=''; C_RESET=''
fi

TERM_LINES=24
TERM_COLS=80
TOTAL=0
DONE=0
SKIPPED=0
FAILED=0
LAST_LABEL=""

term_refresh() {
  local sz l c
  if sz=$(stty size </dev/tty 2>/dev/null); then
    l=${sz%% *}
    c=${sz##* }
  else
    l=$(tput lines 2>/dev/null) || l=24
    c=$(tput cols 2>/dev/null) || c=80
  fi
  [[ "$l" =~ ^[0-9]+$ && "$l" -ge 3 ]] && TERM_LINES=$l || TERM_LINES=24
  [[ "$c" =~ ^[0-9]+$ && "$c" -ge 20 ]] && TERM_COLS=$c || TERM_COLS=80
}

bar_init() {
  [[ $USE_BAR -eq 1 ]] || return
  term_refresh
  printf '\033[1;%dr' $((TERM_LINES - 1))   # scroll region = rows 1..lines-1
  printf '\033[%d;1H\033[K' "$TERM_LINES"   # clear the reserved bottom line
  printf '\033[%d;1H' $((TERM_LINES - 1))   # park cursor inside the scroll region
}

bar_draw() {
  [[ $USE_BAR -eq 1 ]] || return
  local label="$1"
  LAST_LABEL="$label"
  local lines=$TERM_LINES cols=$TERM_COLS
  local pct=0 barw filled empty fillstr emptystr line
  [[ $TOTAL -gt 0 ]] && pct=$(( DONE * 100 / TOTAL ))
  barw=$(( cols / 3 ))
  [[ $barw -lt 10 ]] && barw=10
  [[ $barw -gt 30 ]] && barw=30
  filled=0
  [[ $TOTAL -gt 0 ]] && filled=$(( DONE * barw / TOTAL ))
  empty=$(( barw - filled ))
  printf -v fillstr '%*s' "$filled" ''
  fillstr=${fillstr// /#}
  printf -v emptystr '%*s' "$empty" ''
  emptystr=${emptystr// /.}
  local ok=$(( DONE - FAILED - SKIPPED ))
  (( ok < 0 )) && ok=0
  printf -v line '[%s%s] %3d%% %d/%d (ok:%d err:%d)  %s' \
    "$fillstr" "$emptystr" "$pct" "$DONE" "$TOTAL" "$ok" "$FAILED" "$label"
  if [[ ${#line} -ge $cols ]]; then
    line=${line:0:$((cols - 1))}
  fi
  # colorize counters after sizing: the ok/err tokens sit near the front,
  # so they survive the width truncation above
  line=${line/ok:$ok/${C_GREEN}ok:${ok}${C_RESET}}
  line=${line/err:$FAILED/${C_RED}err:${FAILED}${C_RESET}}
  printf '\0337'                                      # save cursor
  printf '\033[%d;1H\033[0m\033[K' "$lines"           # go to bottom, reset attrs, clear
  printf '%s' "$line"
  printf '\0338'                                      # restore cursor
}

bar_resize() {
  [[ $USE_BAR -eq 1 ]] || return
  bar_init
  bar_draw "$LAST_LABEL"
}

bar_cleanup() {
  [[ $USE_BAR -eq 1 ]] || return
  printf '\033[r'                                     # reset scroll region to full screen
  printf '\033[%d;1H\033[0m\033[K' "$TERM_LINES"
}

cleanup() {
  bar_cleanup
  docker_cleanup
  if [[ -n "$PLAN_FILE" && -e "$PLAN_FILE" ]]; then
    rm -f "$PLAN_FILE"
    PLAN_FILE=""
  fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap bar_resize WINCH

resolve_cache_dir || true
build_plan

TOTAL=$(wc -l < "$PLAN_FILE" | tr -d '[:space:]')
TOTAL=${TOTAL:-0}

if [[ $USE_DOCKER -eq 1 ]]; then
  docker_setup
fi

run_pkg() {
  local spec="$1"
  if [[ $USE_DOCKER -eq 1 ]]; then
    docker exec "$CONTAINER_ID" /opt/bioconda-binaries --flexible -o /out --verbose "$spec" </dev/null
  else
    "$SCRIPT" --flexible -o "$OUTDIR" --verbose "$spec" </dev/null
  fi
}

run_parallel_docker() {
  python3 - "$PLAN_FILE" "$OUTDIR" "$CONTAINER_ID" "$JOBS" "$TOTAL" "$USE_BAR" <<'PYEOF'
import os
import re
import shutil
import signal
import subprocess
import sys
import threading

plan_path = sys.argv[1]
outdir = sys.argv[2]
container_id = sys.argv[3]
jobs = int(sys.argv[4])
total = int(sys.argv[5])
use_bar = sys.argv[6] == "1"

ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
GREEN = "\033[32m" if use_bar else ""
RED = "\033[31m" if use_bar else ""
RESET = "\033[0m" if use_bar else ""

ui_lock = threading.Lock()
state_lock = threading.Lock()
stop_event = threading.Event()
active_procs = set()

done = 0
skipped = 0
failed = 0
active_count = 0
last_label = ""
term_lines = 24
term_cols = 80
needs_resize = False


def refresh_term():
    global term_lines, term_cols
    sz = shutil.get_terminal_size((80, 24))
    term_cols = max(20, sz.columns)
    term_lines = max(3, sz.lines)


def bar_init_locked():
    if not use_bar:
        return
    refresh_term()
    sys.stdout.write(f"\033[1;{term_lines - 1}r")
    sys.stdout.write(f"\033[{term_lines};1H\033[K")
    sys.stdout.write(f"\033[{term_lines - 1};1H")
    sys.stdout.flush()


def bar_draw_locked(label):
    global last_label, needs_resize
    last_label = label
    if not use_bar:
        return
    if needs_resize:
        needs_resize = False
        bar_init_locked()
    pct = (done * 100 // total) if total > 0 else 0
    barw = max(10, min(30, term_cols // 3))
    filled = (done * barw // total) if total > 0 else 0
    bar = "#" * filled + "." * (barw - filled)
    ok = done - failed - skipped
    if ok < 0:
        ok = 0
    meta = f"w:{active_count}/{jobs} ok:{ok} err:{failed}"
    line = f"[{bar}] {pct:3d}% {done}/{total} ({meta})  {label}"
    if len(line) >= term_cols:
        line = line[: term_cols - 1]
    # colorize counters after sizing: the ok/err tokens sit near the front,
    # so they survive the width truncation above (plain length kept for sizing)
    line = line.replace(f"ok:{ok}", f"{GREEN}ok:{ok}{RESET}", 1)
    line = line.replace(f"err:{failed}", f"{RED}err:{failed}{RESET}", 1)
    sys.stdout.write(f"\0337\033[{term_lines};1H\033[0m\033[K{line}\0338")
    sys.stdout.flush()


def bar_cleanup_locked():
    if not use_bar:
        return
    sys.stdout.write(f"\033[r\033[{term_lines};1H\033[0m\033[K")
    sys.stdout.flush()


def emit_line(text, label=None):
    with ui_lock:
        sys.stdout.write(text + "\n")
        sys.stdout.flush()
        bar_draw_locked(label if label is not None else last_label)


def on_winch(signum, frame):
    global needs_resize
    needs_resize = True


def on_stop(signum, frame):
    stop_event.set()
    with state_lock:
        procs = list(active_procs)
    for p in procs:
        try:
            p.terminate()
        except OSError:
            pass


if hasattr(signal, "SIGWINCH"):
    signal.signal(signal.SIGWINCH, on_winch)
signal.signal(signal.SIGINT, on_stop)
signal.signal(signal.SIGTERM, on_stop)


def run_round(round_num):
    global done, skipped, failed, active_count

    round_items = []
    with open(plan_path, "r", encoding="utf-8") as fh:
        for raw in fh:
            parts = raw.rstrip("\n").split("\t")
            if len(parts) == 3 and parts[0] == round_num and parts[1] and parts[2]:
                round_items.append((parts[1], parts[2]))
    if not round_items:
        return

    header = (
        f"=== Round 1: latest version per package ({jobs} workers) ==="
        if round_num == "1"
        else f"=== Round 2: older versions ({jobs} workers) ==="
    )
    emit_line(header, f"R{round_num}")

    idx = 0
    total_round = len(round_items)
    iter_lock = threading.Lock()

    def next_task():
        global done, skipped
        nonlocal idx
        while not stop_event.is_set():
            with iter_lock:
                if idx >= total_round:
                    return None
                pkg, ver = round_items[idx]
                idx += 1
            if os.path.exists(os.path.join(outdir, f"{pkg}_{ver}.txt")):
                with ui_lock:
                    done += 1
                    skipped += 1
                    if skipped % 50 == 0:
                        bar_draw_locked(f"R{round_num} skip {pkg}={ver}")
                continue
            return pkg, ver
        return None

    def worker(wid):
        global done, failed, active_count
        mamba_prefix = f"/tmp/mamba_w{wid}"
        mamba_home = f"/tmp/mamba_home_w{wid}"
        while not stop_event.is_set():
            item = next_task()
            if item is None:
                return
            pkg, ver = item
            spec = f"{pkg}={ver}"
            with ui_lock:
                active_count += 1
                bar_draw_locked(f"R{round_num} {spec}")

            cmd = [
                "docker", "exec",
                "-e", f"MAMBA_ROOT_PREFIX={mamba_prefix}",
                "-e", f"HOME={mamba_home}",
                container_id,
                "/opt/bioconda-binaries",
                "--flexible", "-o", "/out", "--verbose", spec,
            ]
            proc = None
            rc = 1
            out = ""
            err = ""
            try:
                proc = subprocess.Popen(
                    cmd,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                with state_lock:
                    active_procs.add(proc)
                out, err = proc.communicate()
                rc = proc.returncode
            except Exception as exc:
                err = str(exc)
                rc = 1
            finally:
                if proc is not None:
                    with state_lock:
                        active_procs.discard(proc)

            if stop_event.is_set():
                with ui_lock:
                    active_count -= 1
                return

            with ui_lock:
                active_count -= 1
                done += 1
                if rc == 0:
                    bins = [l.strip() for l in out.splitlines() if l.strip()]
                    if bins:
                        preview = ", ".join(bins[:4])
                        if len(bins) > 4:
                            preview += f", +{len(bins) - 4} more"
                        msg = f"{GREEN}[R{round_num} OK]{RESET}   {spec} ({len(bins)}: {preview})"
                    else:
                        msg = f"{GREEN}[R{round_num} OK]{RESET}   {spec} (0 binaries)"
                else:
                    failed += 1
                    err_lines = [
                        ANSI_RE.sub("", l).strip()
                        for l in err.splitlines()
                        if "ERROR:" in l or "critical" in l
                    ]
                    detail = " | ".join(err_lines[:2]) if err_lines else f"exit {rc}"
                    msg = f"{RED}[R{round_num} FAIL]{RESET} {spec} -- {detail}"
                sys.stdout.write(msg + "\n")
                sys.stdout.flush()
                bar_draw_locked(f"R{round_num} {spec}")

    threads = [
        threading.Thread(target=worker, args=(wid,), daemon=True)
        for wid in range(1, jobs + 1)
    ]
    for t in threads:
        t.start()
    while any(t.is_alive() for t in threads):
        for t in threads:
            t.join(timeout=0.2)


with ui_lock:
    bar_init_locked()

try:
    for rnum in ("1", "2"):
        if stop_event.is_set():
            break
        run_round(rnum)
finally:
    with ui_lock:
        bar_cleanup_locked()

if stop_event.is_set():
    sys.exit(130)
print(f"Done: {done}/{total} (skipped: {skipped}, failed: {failed})")
PYEOF
}

if [[ $USE_DOCKER -eq 1 && $JOBS -gt 1 ]]; then
  run_parallel_docker
else
  bar_init

  current_round=""
  last_printed_pkg=""
  while IFS=$'\t' read -r round package ver <&3; do
    [[ -n "$package" && -n "$ver" ]] || continue
    if [[ "$round" != "$current_round" ]]; then
      current_round="$round"
      last_printed_pkg=""
      if [[ "$round" == "1" ]]; then
        echo "=== Round 1: latest version per package ==="
      else
        echo "=== Round 2: older versions ==="
      fi
    fi
    if [[ -e "$OUTDIR/${package}_${ver}.txt" ]]; then
      DONE=$(( DONE + 1 ))
      SKIPPED=$(( SKIPPED + 1 ))
      if (( SKIPPED % 50 == 0 )); then
        bar_draw "R${round} skip ${package}=${ver}"
      fi
      continue
    fi
    if [[ "$package" != "$last_printed_pkg" ]]; then
      echo "$package"
      last_printed_pkg="$package"
    fi
    echo " - $ver"
    bar_draw "R${round} ${package}=${ver}"
    if ! run_pkg "${package}=${ver}"; then
      FAILED=$(( FAILED + 1 ))
    fi
    DONE=$(( DONE + 1 ))
    bar_draw "R${round} ${package}=${ver}"
  done 3< "$PLAN_FILE"
fi

# ---------------------------------------------------------------------------
# Publish to the website directory.
#
# The work dir ($OUTDIR) keeps one versioned file per package *version*
# (<pkg>_<ver>.txt) so Round 2 and resume/skip work. The site, however, serves
# one unversioned file per package: docs/binaries/<pkg>.txt. This pass derives
# that by copying each package's LATEST version into $PUBLISH_DIR, so running
# this script leaves the website ready with no extra manual step.
# ---------------------------------------------------------------------------
publish_latest() {
  [[ $DO_PUBLISH -eq 1 ]] || return 0
  mkdir -p "$PUBLISH_DIR"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$OUTDIR" "$PUBLISH_DIR" <<'PYEOF'
import os
import re
import shutil
import sys

outdir, pubdir = sys.argv[1], sys.argv[2]

PRE_TAGS = {"dev": -4, "alpha": -3, "beta": -2, "pre": -2, "rc": -1}

def ver_key(v):
    out = []
    for p in re.findall(r"\d+|[a-zA-Z]+", v):
        if p.isdigit():
            out.append((2, int(p), ""))
        else:
            pl = p.lower()
            out.append((0, PRE_TAGS[pl], pl) if pl in PRE_TAGS else (1, 0, pl))
    out.append((1, 0, ""))
    return out

# Group <pkg>_<ver>.txt files by package, keeping the highest version of each.
latest = {}  # pkg -> (ver, filename)
for fn in os.listdir(outdir):
    if not fn.endswith(".txt") or "_" not in fn:
        continue
    pkg, ver = fn[:-4].rsplit("_", 1)
    if not pkg or not ver:
        continue
    cur = latest.get(pkg)
    if cur is None or ver_key(ver) > ver_key(cur[0]):
        latest[pkg] = (ver, fn)

published = 0
for pkg, (ver, fn) in latest.items():
    shutil.copyfile(os.path.join(outdir, fn), os.path.join(pubdir, pkg + ".txt"))
    published += 1
print(f"Published {published} package binary lists to {pubdir}")
PYEOF
  else
    # Fallback without python3: pick the lexically greatest version per package.
    local file base pkg ver last_pkg best_ver best_file
    last_pkg=""; best_ver=""; best_file=""
    for file in $(ls "$OUTDIR"/*_*.txt 2>/dev/null | sort); do
      base=${file##*/}; base=${base%.txt}
      pkg=${base%_*}; ver=${base##*_}
      [[ -n "$pkg" && -n "$ver" ]] || continue
      if [[ "$pkg" != "$last_pkg" ]]; then
        [[ -n "$best_file" ]] && cp "$best_file" "$PUBLISH_DIR/$last_pkg.txt"
        last_pkg="$pkg"; best_ver="$ver"; best_file="$file"
      elif [[ "$ver" > "$best_ver" ]]; then
        best_ver="$ver"; best_file="$file"
      fi
    done
    [[ -n "$best_file" ]] && cp "$best_file" "$PUBLISH_DIR/$last_pkg.txt"
    echo "Published package binary lists to $PUBLISH_DIR (fallback mode)"
  fi
}

publish_latest
