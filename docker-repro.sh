#!/usr/bin/env bash
# Reproduce the bug from any host (macOS/Windows/Linux) using Docker Desktop.
# Builds the pinned Linux image and runs repro.sh inside it, with the repo bind-mounted
# read-only and the install happening on the container's native overlayfs.
set -euo pipefail
cd "$(dirname "$0")"
img="pnpm-gvs-bin-bug:11.7.0"
docker build -q -t "$img" . >/dev/null
exec docker run --rm \
  -v "$PWD":/src:ro \
  "$img" bash -c '
    set -e
    cp -r /src/. /work/
    rm -rf /work/.pnpm /work/node_modules    # ensure a clean start on native FS
    bash /work/repro.sh
  '
