# Linux + Node 24 + pnpm 11.7.0, matching office-bohemia CI. The host OS is
# irrelevant: Docker runs this on a Linux kernel with an overlayfs/ext4 store, where
# packages are HARD LINKED from the content-addressable store (no reflink), which is
# the precondition for this bug. (On macOS/Windows pnpm reflink-copies into fresh
# inodes and the store/.bin relationship differs.)
FROM node:24-bookworm
RUN npm install -g pnpm@11.7.0
WORKDIR /work
