#!/usr/bin/env sh
# Minimal reproduction for pnpm GVS bin-shim missing-execute-bit bug.
#
# Outcome:
#   * macOS:  bin shims get mode 755, the cowsay binary runs.
#   * Linux:  bin shims get mode 644, `node_modules/.bin/cowsay` fails with
#             `sh: 1: cowsay: Permission denied` (exit 126).
#
# The only knob that flips this is `enableGlobalVirtualStore: true` in
# `pnpm-workspace.yaml`. Remove it and the same install on the same Linux
# host produces mode 755.

set -eu

cd "$(dirname "$0")"

rm -rf node_modules

echo "==> pnpm install (enableGlobalVirtualStore: true, pnpm $(pnpm --version), $(uname -s))"
pnpm install --silent

echo
echo "==> node_modules/.bin/ shim modes"
ls -la node_modules/.bin/

echo
echo "==> Attempt to run cowsay via the shim that pnpm just produced"
if node_modules/.bin/cowsay hello 2>&1; then
  echo
  echo "RESULT: shim ran successfully — bug NOT reproduced on this host."
  exit 0
else
  rc=$?
  echo
  echo "RESULT: shim failed with exit $rc — bug REPRODUCED."
  echo "        Expected exit 0 with a cow ASCII; got Permission denied."
  exit "$rc"
fi
