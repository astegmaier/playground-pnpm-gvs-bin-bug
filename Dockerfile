# Linux + Node 24 + pnpm 11.7.0, matching office-bohemia CI. Use this for a clean,
# disposable environment that won't touch any pnpm store on your host. The bug itself
# is OS-agnostic and also reproduces natively (see ./repro.sh on macOS/WSL) because
# `packageImportMethod: hardlink` (pnpm-workspace.yaml) keeps the store bin sharing the
# 0o644 CAFS inode even on CoW filesystems, and the trigger (linkBin's lexical
# early-return) does not depend on the kernel/filesystem.
FROM node:24-bookworm
RUN npm install -g pnpm@11.7.0
WORKDIR /work
