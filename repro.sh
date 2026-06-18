#!/usr/bin/env bash
# Faithful reproduction of the office-bohemia pnpm global-virtual-store bin
# executable-bit bug — the exact sequence from ISSUE.md, with checks and messages.
#
# It models azure/build-pipelines/pr-build.yaml:
#   * The agent VHD is baked from `master`, which runs `yarn install` (nodeLinker:
#     node-modules) -> a YARN node_modules: real dirs + executable .bin/<name>
#     -> ../<pkg>/<bin> symlinks.
#   * The PR build runs `pnpm install` over that node_modules with a cold global
#     virtual store. pnpm imports each bin at its published 0o644 mode, and for
#     direct deps the yarn .bin symlink lexically matches cmd.path (publicHoistPattern),
#     so linkBin early-returns and never chmods. lage/rumdl stay 0o644 (Permission
#     denied); typescript (published 0o755) is immune.
#
# No `pnpm fetch`, no manual `chmod`. Reproduces on Linux, WSL, Docker, and macOS.
set -e
cd "$(dirname "$0")"

# --- Prerequisites ---------------------------------------------------------------------
case "$(pwd -P)" in
  /mnt/*)
    echo "ERROR: This repo is on a Windows drive ($(pwd -P)). In WSL, copy it to the Linux" >&2
    echo "       filesystem (~) first, then re-run ./repro.sh from there." >&2
    exit 2 ;;
esac
if ! command -v corepack >/dev/null 2>&1; then
  echo "ERROR: corepack not found. Install Node 18+ (it bundles corepack), then re-run." >&2
  exit 2
fi
echo "Using corepack $(corepack --version) on $(uname -s)"
echo

mode() { local t; t="$(readlink -f "node_modules/.bin/$1" 2>/dev/null || true)"; if [ -n "$t" ] && [ -e "$t" ]; then stat -c '%a' "$t" 2>/dev/null || stat -f '%Lp' "$t"; else echo MISS; fi; }

# --- The steps (identical to ISSUE.md) -------------------------------------------------

echo "== Reset =="
echo "\$ rm -rf .pnpm .yarn node_modules"
rm -rf .pnpm .yarn node_modules

echo
echo "== Step 1: VHD bake — yarn install (nodeLinker: node-modules, from .yarnrc.yml) =="
echo "\$ corepack yarn@4.12.0 install"
corepack yarn@4.12.0 install >/dev/null 2>&1
echo "   node_modules/lage is a $([ -L node_modules/lage ] && echo symlink || echo 'real dir'); .bin/lage -> $(readlink node_modules/.bin/lage) (mode $(mode lage), executable)"

echo
echo "== Step 2: PR build — pnpm install over the yarn node_modules with a COLD store =="
echo "\$ corepack pnpm@11.7.0 install"
corepack pnpm@11.7.0 install >/dev/null 2>&1
echo "   lage=$(mode lage)  rumdl=$(mode rumdl)   (0o644 published, cached yarn .bin -> linkBin early-returns -> NOT executable)"
echo "   tsc=$(mode tsc)   (typescript publishes its bin 0o755 -> immune)"

echo
echo "== Verdict =="
bins_ok=1
./check-bins.sh || bins_ok=0
echo
echo "== Running a bin the way CI does =="
echo "\$ node_modules/.bin/lage --help"
if node_modules/.bin/lage --help >/dev/null; then   # stderr (the error) stays visible
  echo "   lage ran OK (bug NOT reproduced on this host)"
  [ "$bins_ok" -eq 1 ] || { echo "   (but check-bins.sh flagged a non-executable bin — see above)"; exit 1; }
  exit 0
else
  echo "   ^^ lage's bin is not executable — this is the build's"
  echo "      'sh: 1: lage: Permission denied' failure (exit 126 on Linux/CI)."
  exit 1
fi
