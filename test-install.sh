#!/usr/bin/env bash
# Loops COLD-store installs and checks bin executability after each.
#
# COLD STORE IS REQUIRED. Once fixBin (or the workaround) flips a bin's shared CAFS
# inode to 0o755, the repo-local store carries it forward and the bug can't re-fire.
# So each iteration wipes the repo-local store (.pnpm/) AND node_modules. The store
# lives inside the repo (see storeDir in pnpm-workspace.yaml) so it's on the same
# filesystem as node_modules — required for the hardlink import the bug depends on.
set -u
iterations="${1:-50}"
echo "Running $iterations cold-store install iterations..."
fails=0
for i in $(seq 1 "$iterations"); do
  rm -rf .pnpm node_modules
  pnpm install --silent >/dev/null 2>&1
  if ! out="$(./check-bins.sh)"; then
    echo "iteration $i: REPRODUCED"
    echo "$out" | sed 's/^/    /'
    fails=$((fails + 1))
  fi
done
echo "----"
echo "$fails / $iterations iterations reproduced the bug"
[ "$fails" -gt 0 ] && exit 1 || exit 0
