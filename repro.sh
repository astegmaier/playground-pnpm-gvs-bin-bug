#!/usr/bin/env bash
# Single guaranteed-cold run: wipe the repo-local pnpm store + node_modules, install,
# and report whether any bin's symlink TARGET lacks the executable bit.
set -eu
rm -rf .pnpm node_modules
pnpm install
./check-bins.sh
