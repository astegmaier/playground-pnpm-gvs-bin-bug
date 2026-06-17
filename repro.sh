#!/usr/bin/env bash
# Deterministic reproduction of the pnpm global-virtual-store bin executable-bit bug.
#
# Runs natively on any Linux, including WSL (Ubuntu) and a Docker container.
# On macOS/Windows it will NOT reproduce (pnpm reflink-copies into fresh inodes) — use
# ./docker-repro.sh there instead. See README.md for the full mechanism.
set -euo pipefail
cd "$(dirname "$0")"

# --- Prerequisite checks ---------------------------------------------------------------

# 1) WSL/Linux filesystem check. The repo MUST live on a native Linux filesystem (ext4),
#    e.g. ~/ in WSL. If it's on a Windows drive mounted into WSL (/mnt/c/...), the
#    filesystem is 9p/drvfs, which does not behave like ext4 and will not reproduce the
#    bug. This is the #1 reason a WSL repro "doesn't work".
case "$(pwd -P)" in
  /mnt/*)
    echo "ERROR: This repo is on a Windows drive ($(pwd -P))." >&2
    echo "       In WSL, move it to the Linux filesystem first, e.g.:" >&2
    echo "         cp -r \"$(pwd -P)\" ~/playground-pnpm-gvs-bin-bug && cd ~/playground-pnpm-gvs-bin-bug" >&2
    echo "       then re-run ./repro.sh from there." >&2
    exit 2 ;;
esac

# 2) pnpm. Prefer the repo-pinned version (packageManager: pnpm@11.7.0) via corepack,
#    which ships with Node. Fall back to whatever pnpm is on PATH (with a warning).
if command -v corepack >/dev/null 2>&1; then
  corepack enable >/dev/null 2>&1 || true
fi
if ! command -v pnpm >/dev/null 2>&1; then
  echo "ERROR: pnpm not found. Install Node 18+ (which includes corepack), then re-run." >&2
  echo "       e.g. in WSL Ubuntu:  sudo apt-get update && sudo apt-get install -y nodejs npm && sudo corepack enable" >&2
  exit 2
fi
echo "Using $(pnpm --version | sed 's/^/pnpm /') on $(uname -s) ($(df -T . | awk 'NR==2{print $2}') filesystem)"
echo

storebin() { readlink -f "node_modules/.bin/$1"; }

# --- The 3-step deterministic reproduction ---------------------------------------------

echo "== Step 1: normal install =="
# A fresh install creates node_modules/.bin/<name>. Because .bin/<name> does not exist
# yet, linkBin runs ensureExecutable -> bin-links fixBin -> chmod(0o755) on the store bin.
# Everything ends up executable. This is the build that populates the cached node_modules.
rm -rf .pnpm node_modules
pnpm install --no-frozen-lockfile >/dev/null 2>&1
echo "   node_modules/.bin/lage target mode: $(stat -c '%a' "$(storebin lage)")  (executable)"

echo "== Step 2: force the store bins non-executable (0o644) under the existing node_modules =="
# NOTE: this step is a STAND-IN. It directly recreates the on-disk state that triggers the
# bug — a 0o644 store bin while node_modules/.bin/<name> already points at it — WITHOUT yet
# proving how CI organically reaches that state. (CI builds its VHD from `master`, which runs
# `yarn install`, then PR builds run `pnpm install` with the global virtual store over it; the
# exact step that leaves the store bin at 0o644 is still under investigation — see
# office-bohemia/scripts/pnpm-migration/logs/gvs/bin-shim-race-investigation.md.)
# Because the mechanism below (linkBin's early-return) is OS-agnostic, this repro fires on
# macOS and Windows too, not just Linux.
for b in node_modules/.bin/*; do chmod 644 "$(readlink -f "$b")" 2>/dev/null || true; done
echo "   node_modules/.bin/lage target mode: $(stat -c '%a' "$(storebin lage)")  (NOT executable); .bin symlink still present"

echo "== Step 3: the incremental install =="
# linkBin sees node_modules/.bin/lage already exists and points at the correct target, so
# it EARLY-RETURNS before ensureExecutable. fixBin never runs; the bin stays 0o644.
pnpm install --no-frozen-lockfile >/dev/null 2>&1
echo "   node_modules/.bin/lage target mode: $(stat -c '%a' "$(storebin lage)")  (still NOT executable)"

echo
echo "== Verdict =="
./check-bins.sh
echo
echo "== Running a bin like CI does (prettier is pure-JS, no native deps) =="
if node_modules/.bin/prettier --version >/dev/null 2>&1; then
  echo "   prettier ran OK (bug not reproduced)"
else
  code=$?
  echo "   >>> 'prettier' failed with exit $code — the 'sh: 1: <bin>: Permission denied' CI failure <<<"
  exit 1
fi
