#!/usr/bin/env bash
# Deterministic reproduction of the pnpm GVS bin executable-bit bug.
# Run on Linux (e.g. via ./docker-repro.sh). See README.md for the mechanism.
set -euo pipefail
cd "$(dirname "$0")"

storebin() { readlink -f "node_modules/.bin/$1"; }

echo "== Step 1: normal install =="
# A fresh install creates node_modules/.bin/<name> AND, because .bin/<name> does not
# exist yet, runs ensureExecutable -> bin-links fixBin -> chmod(0o755) on the store
# bin. Everything ends up executable. This is the build that populates the cached
# node_modules.
rm -rf .pnpm node_modules
pnpm install --no-frozen-lockfile >/dev/null 2>&1
echo "   node_modules/.bin/lage target mode: $(stat -c '%a' "$(storebin lage)")  (executable)"

echo "== Step 2: restore a non-executable store cache under the existing node_modules =="
# pnpm fetch (used to pre-seed the store in CI/VHD images) leaves store bins at 0o644 —
# it never links or chmods bins. CI caches the pnpm store and node_modules
# INDEPENDENTLY, so a store cache saved at this 0o644 state can be restored underneath
# a node_modules cache whose .bin symlinks already exist. Recreate that exact on-disk
# state: reset every store bin to 0o644 while leaving node_modules/.bin untouched.
for b in node_modules/.bin/*; do chmod 644 "$(readlink -f "$b")" 2>/dev/null || true; done
echo "   node_modules/.bin/lage target mode: $(stat -c '%a' "$(storebin lage)")  (NOT executable); .bin symlink still present"

echo "== Step 3: the incremental install =="
# linkBin sees node_modules/.bin/lage already exists and points at the correct target,
# so it EARLY-RETURNS before ensureExecutable. fixBin never runs; the bin stays 0o644.
pnpm install --no-frozen-lockfile >/dev/null 2>&1
echo "   node_modules/.bin/lage target mode: $(stat -c '%a' "$(storebin lage)")  (still NOT executable)"

echo
echo "== Verdict =="
./check-bins.sh
echo
echo "== Running the bin like CI does =="
if node_modules/.bin/lage --help >/dev/null 2>&1; then
  echo "   lage ran OK (bug not reproduced)"
else
  code=$?
  echo "   >>> 'lage' failed with exit $code — the 'sh: 1: lage: Permission denied' CI failure <<<"
  exit 1
fi
