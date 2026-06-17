#!/usr/bin/env bash
# Loops cold-store installs and checks bin executability after each.
#
# COLD STORE IS REQUIRED. Once bin-links' fixBin flips a bin's shared CAFS inode
# to 0o755, the global store carries 0o755 forward and the bug can no longer fire
# for that package (this is why a warm CI store / build 50367605 passes). Each
# iteration therefore uses a fresh, throwaway store dir.
set -u
iterations="${1:-50}"
echo "Running $iterations cold-store install iterations..."
fails=0
for i in $(seq 1 "$iterations"); do
  store="$(mktemp -d "${TMPDIR:-/tmp}/gvs-bin-store.XXXXXX")"
  rm -rf node_modules
  pnpm install --store-dir "$store" --silent >/dev/null 2>&1
  if ! out="$(./check-bins.sh)"; then
    echo "iteration $i: REPRODUCED"
    echo "$out" | sed 's/^/    /'
    fails=$((fails + 1))
  fi
  rm -rf "$store"
done
echo "----"
echo "$fails / $iterations iterations reproduced the bug"
[ "$fails" -gt 0 ] && exit 1 || exit 0
