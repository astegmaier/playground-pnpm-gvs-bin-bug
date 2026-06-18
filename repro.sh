#!/usr/bin/env bash
# Faithful reproduction of the office-bohemia pnpm global-virtual-store bin
# executable-bit bug — modeled exactly on what the remote PR build does.
#
# In CI (azure/build-pipelines/pr-build.yaml):
#   * The build agent's VHD is baked from `master`, which runs `yarn install`
#     (nodeLinker: node-modules). So the agent starts with a YARN node_modules:
#     real package dirs + .bin/<name> -> ../<pkg>/<bin> symlinks (executable).
#   * The PR branch (ansteg/pnpm-gvs) checks out with a committed pnpm-lock.yaml
#     and NO yarn.lock. node_modules is gitignored, so the yarn node_modules
#     PERSISTS. There is NO pnpm store yet (yarn doesn't populate one) -> COLD.
#   * `pnpm install --no-frozen-lockfile` then runs over the yarn node_modules with
#     a cold global virtual store. It imports every bin fresh at its published
#     0o644 mode, and for direct deps the pre-existing yarn .bin symlink lexically
#     matches pnpm's cmd.path (because of publicHoistPattern), so linkBin
#     early-returns and never chmods. lage/rumdl stay 0o644 -> Permission denied.
#     typescript publishes its bins 0o755, so it is immune.
#
# This script reproduces that exact sequence. No `pnpm fetch`, no manual `chmod`.
# Reproduces on Linux, WSL, Docker, AND macOS (packageImportMethod: hardlink keeps
# the store bin sharing the 0o644 CAFS inode even on CoW filesystems).
set -euo pipefail
cd "$(dirname "$0")"

# --- Prerequisites ---------------------------------------------------------------------
case "$(pwd -P)" in
  /mnt/*)
    echo "ERROR: This repo is on a Windows drive ($(pwd -P)). In WSL, copy it to the Linux" >&2
    echo "       filesystem (~) first, then re-run ./repro.sh from there." >&2
    exit 2 ;;
esac
if command -v corepack >/dev/null 2>&1; then corepack enable >/dev/null 2>&1 || true; fi
PNPM="pnpm"; YARN="yarn"
command -v corepack >/dev/null 2>&1 && { PNPM="corepack pnpm"; YARN="corepack yarn"; }
if ! command -v corepack >/dev/null 2>&1 && ! command -v pnpm >/dev/null 2>&1; then
  echo "ERROR: Node 18+ (with corepack) or pnpm is required." >&2; exit 2
fi
echo "Using $($PNPM --version 2>/dev/null | sed 's/^/pnpm /') on $(uname -s)"
echo

mode() { local t; t="$(readlink -f "node_modules/.bin/$1" 2>/dev/null || true)"; if [ -n "$t" ] && [ -e "$t" ]; then stat -c '%a' "$t" 2>/dev/null || stat -f '%Lp' "$t"; else echo MISS; fi; }

# Keep the committed package.json pristine — it is the pnpm (PR) state; we only flip
# `packageManager` to yarn for the bake step and restore it afterward.
cp package.json .package.json.orig
trap 'mv -f .package.json.orig package.json 2>/dev/null || true; rm -f .yarnrc.yml yarn.lock' EXIT

# Clean slate (a fresh agent).
rm -rf node_modules .pnpm yarn.lock .yarnrc.yml

# --- Step 1: the VHD bake — `yarn install` (what office-bohemia's master VHD runs) -----
echo "== Step 1: VHD bake — yarn install (master uses nodeLinker: node-modules) =="
node -e 'const p=require("./package.json"); p.packageManager="yarn@4.12.0"; require("fs").writeFileSync("package.json", JSON.stringify(p,null,2)+"\n")'
cat > .yarnrc.yml <<'YML'
nodeLinker: node-modules
nmMode: classic
enableScripts: false
npmRegistryServer: "https://registry.npmjs.org"
YML
$YARN install >/dev/null 2>&1
echo "   yarn node_modules built: node_modules/lage is a $([ -L node_modules/lage ] && echo symlink || echo 'real dir'); .bin/lage -> $(readlink node_modules/.bin/lage) (mode $(mode lage), executable)"

# --- Step 2: the PR build — `pnpm install` over yarn's node_modules, cold store ---------
echo
echo "== Step 2: PR build — pnpm install over the yarn node_modules with a COLD store =="
# Restore the PR state: pnpm package.json + the committed (up-to-date) pnpm-lock.yaml,
# remove the yarn artifacts. node_modules (yarn's) persists. No pnpm store exists yet.
rm -f .yarnrc.yml yarn.lock
mv -f .package.json.orig package.json; cp package.json .package.json.orig
$PNPM install --no-frozen-lockfile >/dev/null 2>&1
echo "   lage=$(mode lage)  rumdl=$(mode rumdl)   (0o644 published, cached yarn .bin -> linkBin early-returns -> NOT executable)"
echo "   tsc=$(mode tsc)   (typescript publishes its bin 0o755 -> immune)"

echo
echo "== Verdict =="
# Run the checker without letting `set -e` abort the script when it reports the bug,
# so the executable demonstration below always runs and owns the final exit code.
bins_ok=1
./check-bins.sh || bins_ok=0
echo
echo "== Running a bin the way CI does =="
if node_modules/.bin/lage --help >/dev/null 2>&1; then
  echo "   lage ran OK (bug NOT reproduced on this host)"
  [ "$bins_ok" -eq 1 ] || { echo "   (but check-bins.sh flagged a non-executable bin — see above)"; exit 1; }
  exit 0
else
  code=$?
  echo "   >>> 'lage' failed with exit $code — the 'sh: 1: lage: Permission denied' CI failure <<<"
  exit 1
fi
