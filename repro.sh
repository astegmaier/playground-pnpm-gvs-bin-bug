#!/usr/bin/env bash
# Deterministic, ORGANIC reproduction of the pnpm global-virtual-store bin
# executable-bit bug. No manual `chmod` anywhere — the non-executable (0o644)
# store bin is produced by a real `pnpm fetch`, exactly as a cold CI store is.
#
# Reproduces on Linux, WSL (Ubuntu), Docker, AND macOS — the mechanism
# (linkBin's lexical early-return) is OS-agnostic, and `packageImportMethod:
# hardlink` (see pnpm-workspace.yaml) keeps the store bin sharing the 0o644
# CAFS inode even on CoW filesystems (APFS/Btrfs/XFS).
#
# See README.md / ISSUE.md for the full mechanism.
set -euo pipefail
cd "$(dirname "$0")"

# --- Prerequisite checks ---------------------------------------------------------------

# WSL/Linux filesystem check. The repo MUST live on a native filesystem (ext4/apfs),
# NOT a Windows drive mounted into WSL (/mnt/c/...), whose 9p/drvfs layer breaks the
# hardlink import the bug relies on.
case "$(pwd -P)" in
  /mnt/*)
    echo "ERROR: This repo is on a Windows drive ($(pwd -P))." >&2
    echo "       In WSL, move it to the Linux filesystem first, e.g.:" >&2
    echo "         cp -r \"$(pwd -P)\" ~/playground-pnpm-gvs-bin-bug && cd ~/playground-pnpm-gvs-bin-bug" >&2
    echo "       then re-run ./repro.sh from there." >&2
    exit 2 ;;
esac

# pnpm. Prefer the repo-pinned version (packageManager: pnpm@11.7.0) via corepack.
if command -v corepack >/dev/null 2>&1; then
  corepack enable >/dev/null 2>&1 || true
fi
if ! command -v pnpm >/dev/null 2>&1; then
  echo "ERROR: pnpm not found. Install Node 18+ (which includes corepack), then re-run." >&2
  exit 2
fi
echo "Using pnpm $(pnpm --version) on $(uname -s)"
echo

# Resolve a bin's symlink target the same way the shell does (follow the link),
# then read the TARGET's mode (a symlink's own mode is always rwx).
storebin() { readlink -f "node_modules/.bin/$1" 2>/dev/null || true; }
mode() { local t; t="$(storebin "$1")"; if [ -n "$t" ] && [ -e "$t" ]; then stat -c '%a' "$t" 2>/dev/null || stat -f '%Lp' "$t"; else echo MISS; fi; }

# Keep the committed package.json / lockfile pristine — restore them on exit.
cp package.json .package.json.orig
[ -f pnpm-lock.yaml ] && cp pnpm-lock.yaml .pnpm-lock.yaml.orig || true
cleanup() {
  mv -f .package.json.orig package.json 2>/dev/null || true
  [ -f .pnpm-lock.yaml.orig ] && mv -f .pnpm-lock.yaml.orig pnpm-lock.yaml 2>/dev/null || true
  rm -rf .nm-cache
}
trap cleanup EXIT

# Master ("cached") dependency set — what node_modules is built from and cached.
MASTER='{"name":"playground-pnpm-gvs-bin-bug","private":true,"packageManager":"pnpm@11.7.0","dependencies":{"lage":"2.15.9","rumdl":"0.2.4"}}'
# PR dependency set — the master set PLUS one brand-new dependency (the PR diff).
PR='{"name":"playground-pnpm-gvs-bin-bug","private":true,"packageManager":"pnpm@11.7.0","dependencies":{"lage":"2.15.9","rumdl":"0.2.4","prettier":"3.3.3"}}'

# --- The reproduction ------------------------------------------------------------------

echo "== Step 1: the 'master' build — populates the node_modules that CI caches =="
# A fresh install creates node_modules/.bin/<name>. Because .bin/<name> does not exist
# yet, linkBin runs ensureExecutable -> bin-links fixBin -> chmod(0o755) on the store bin.
# Everything is executable. (lage/rumdl declare platform optionalDependencies — fsevents,
# @rumdl/cli-* — which is the office-bohemia signature, but it isn't what triggers the bug.)
printf '%s\n' "$MASTER" > package.json
rm -rf .pnpm node_modules pnpm-lock.yaml
pnpm install --no-frozen-lockfile >/dev/null 2>&1
echo "   lage=$(mode lage)  rumdl=$(mode rumdl)   (executable)"

echo
echo "== Step 2: model the CI cache topology — cached node_modules + a COLD store =="
# CI caches node_modules and the pnpm store INDEPENDENTLY. A build can restore a warm
# node_modules on top of a store cache that MISSED (cold). A cold store is repopulated by
# fetching every package fresh — and a freshly fetched bin keeps its PUBLISHED 0o644 mode:
# `pnpm fetch` writes the store bins but NEVER chmods them (only linkBin's ensureExecutable
# does). This is the organic source of the 0o644 store bin — no `chmod` required.
cp -a node_modules .nm-cache                 # the node_modules cache (survives across builds)
rm -rf .pnpm/store .pnpm/cache node_modules   # the store cache MISSED -> cold
CI=true pnpm fetch >/dev/null 2>&1            # repopulate the cold store at published 0o644
rm -rf node_modules && mv .nm-cache node_modules   # restore the cached node_modules
echo "   store lage bin mode after fetch: $(mode lage)  (NOT executable); .bin/lage symlink still present"

echo
echo "== Step 3: the PR build — pnpm install over (cached node_modules + cold 0o644 store) =="
# The PR's package.json adds one new dependency (prettier) — the PR diff. The install runs.
#  * lage/rumdl: their .bin symlink already exists and (because publicHoistPattern routes the
#    root through linkBinsOfImporter) matches cmd.path lexically, so linkBin EARLY-RETURNS
#    before ensureExecutable. fixBin never runs; the 0o644 store bin stays non-executable.
#  * prettier: brand-new, no pre-existing .bin, so linkBin creates it AND runs ensureExecutable
#    -> 0o755. The SAME install fixes the new bin but not the cached ones.
printf '%s\n' "$PR" > package.json
pnpm install --no-frozen-lockfile >/dev/null 2>&1
echo "   lage=$(mode lage)  rumdl=$(mode rumdl)  (cached -> still NOT executable)"
echo "   prettier=$(mode prettier)  (new in PR -> correctly executable)"

echo
echo "== Verdict =="
./check-bins.sh
echo
echo "== Running a cached bin the way CI does =="
if node_modules/.bin/lage --help >/dev/null 2>&1; then
  echo "   lage ran OK (bug NOT reproduced on this host)"
else
  code=$?
  echo "   >>> 'lage' failed with exit $code — the 'sh: 1: lage: Permission denied' CI failure <<<"
  exit 1
fi
