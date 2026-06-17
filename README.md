# pnpm GVS: `node_modules/.bin/<name>` left non-executable on incremental installs

Under `enableGlobalVirtualStore` on **Linux**, `pnpm install` can leave bins in
`node_modules/.bin/` **non-executable**, so running them dies with:

```
sh: 1: lage: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

This is **deterministic and reproducible** — see `./docker-repro.sh` below.

## TL;DR of the bug

`linkBin` (in `@pnpm/bins.linker`) has a fast-path at the top:

```ts
// Skip if the existing bin already references the correct target.
const stat = await fs.lstat(externalBinPath)
if (stat.isSymbolicLink()) {
  const target = await fs.readlink(externalBinPath)
  if (target === cmd.path || path.resolve(binsDir, target) === path.resolve(cmd.path)) {
    return   // <-- returns BEFORE ensureExecutable()/fixBin
  }
}
```

It returns **before** `ensureExecutable()` (which calls `bin-links`' `fixBin` to
`chmod(0o755)`). So if `node_modules/.bin/<name>` already exists pointing at the right
target, **and** that target (the package's bin file in the global virtual store) is
**not executable**, `pnpm install` never makes it executable — and exits successfully.

Both conditions occur naturally with the global virtual store on Linux + incremental/cached installs:

- **The store bin is `0o644`.** `pnpm fetch` (used to pre-seed the store in CI / VHD
  images) populates the store **without linking or chmod-ing bins**, so store bin files
  sit at their published mode. Many popular packages publish their bin at `0o644`
  (`lage`, `rumdl`, `storywright`, `prettier`, …); only `fixBin` ever makes them `+x`.
  Packages that publish their bin `0o755` (`typescript`, `eslint`) are immune.
- **`.bin/<name>` already exists.** CI does **incremental installs** and caches the pnpm
  store and `node_modules` *independently*. A store cache saved at the `pnpm fetch`
  (`0o644`) state, restored under a `node_modules` cache whose `.bin` symlinks already
  exist, is exactly the early-return precondition.

With the global virtual store, `.bin/<name>` is a **symlink** to the store bin, and the
kernel execs the **target** — so the target's missing `+x` is what causes
`Permission denied`. (Without `preferSymlinkedExecutables`, pnpm writes a cmd-shim
*script* that runs the target via `node`, needing no `+x`, which hides the bug.)

## Reproduce it

Both paths run the same `repro.sh` and print this tail when the bug reproduces:

```
FAIL: 5 bin(s) not executable — bug reproduced
>>> 'prettier' failed with exit 126 — the 'sh: 1: <bin>: Permission denied' CI failure <<<
```

### Option A — WSL / native Linux (no Docker)

WSL is Linux (ext4: hard links, no reflink), so the bug reproduces natively. From a
**WSL Ubuntu** shell:

```bash
# 0. One-time: make sure Node + corepack are available (provides pnpm automatically).
#    If `node --version` fails:  sudo apt-get update && sudo apt-get install -y nodejs npm
sudo corepack enable        # lets the repo use its pinned pnpm@11.7.0

# 1. Put the repo on the WSL Linux filesystem — NOT on /mnt/c (a Windows drive).
#    /mnt/c is drvfs and will NOT reproduce the bug. Your home dir (~) is correct.
cd ~
git clone <this-repo> playground-pnpm-gvs-bin-bug
cd playground-pnpm-gvs-bin-bug

# 2. Run it.
./repro.sh
```

`repro.sh` refuses to run from `/mnt/*` and tells you how to move it, so you can't
accidentally test on the wrong filesystem (the #1 reason a WSL repro "doesn't work").

### Option B — any host with Docker (macOS / Windows / Linux)

```bash
./docker-repro.sh
```

This builds a Linux image (overlayfs, hard-linked store — no reflink), pinned to
Node 24 + pnpm 11.7.0, and runs `repro.sh` inside it. Use this on macOS/Windows, where a
native run will **not** reproduce (pnpm reflink-copies into fresh inodes there).

### The 3 steps (`repro.sh`)

1. **Normal install** — `.bin/lage` is created fresh, so `ensureExecutable`/`fixBin`
   runs and the store bin becomes `0o755`. (This is the build that saves the cached
   `node_modules`.)
2. **Restore a non-executable store cache** — reset the store bins to `0o644` while
   leaving `node_modules/.bin` in place. This recreates what CI does when it restores an
   independently-cached, `pnpm fetch`-seeded (`0o644`) store underneath a cached
   `node_modules`.
3. **Incremental install** — `linkBin` early-returns (the `.bin` symlink already points
   at the target), `fixBin` never runs, and the bin stays `0o644` → `Permission denied`.

`check-bins.sh` follows each `.bin` symlink to its **target** and checks the exec bit
(`ls -l node_modules/.bin` is misleading — a symlink's own mode is always `lrwxrwxrwx`).

## Why it does NOT reproduce on macOS/Windows or with a cold store

- **macOS/Windows (native)**: pnpm imports via reflink/copy (fresh inode); the store/.bin
  executable-bit relationship differs and these hosts don't hit the early-return + `0o644`
  combination the same way. Use Option B (Docker) — or Option A inside **WSL**, which is
  real Linux.
- **A truly cold store** (fresh `node_modules`, no cache): `.bin/<name>` doesn't exist
  yet, so the early-return doesn't fire, `fixBin` runs, and bins come out `0o755`. The
  bug needs the **incremental / cached** state, not a cold one. (This is why earlier
  "cold store" repro attempts failed.)

## Config (`pnpm-workspace.yaml`)

> In pnpm 11, only auth/registry come from `.npmrc`; everything else must be in
> `pnpm-workspace.yaml` (<https://pnpm.io/settings>).

| Setting | Why |
| --- | --- |
| `enableGlobalVirtualStore: true` | The bug only exists in the GVS symlink layout. Must be explicit — pnpm auto-disables it in CI. |
| `preferSymlinkedExecutables: true` | Makes `.bin/<name>` a symlink to the store bin (so the target's `+x` matters). Without it the cmd-shim script hides the bug. Do **not** use `nodeLinker: hoisted` — it bypasses GVS. |
| `packageImportMethod: hardlink` | The store bin shares the CAFS inode; forces hardlink even on CoW filesystems. |
| `storeDir/cacheDir/stateDir: .pnpm/...` | Repo-local, gitignored pnpm state. `rm -rf .pnpm node_modules` = guaranteed clean, isolated start; in-repo store is same-filesystem (required for hardlink import). |

## Workaround

A `postinstall` that walks `node_modules/.bin` and chmods any entry whose **target**
lacks `+x`, using `fs.statSync` + `fs.chmodSync` (both follow the symlink). office-bohemia
ships this as `ensureBinShimsExecutable()` in `common/scripts/postinstall.js`. Do **not**
use `fs.lstatSync` — it reads the symlink's own `0o777` mode and the check never fires.

## Proper fix (upstream pnpm)

Re-assert executability on `linkBin`'s early-return path: before returning, if the target
lacks `+x`, run `ensureExecutable`. This keeps the early-return cheap for already-correct
bins but never ships a non-runnable one. Alternatively, make the store-seeding path
(`pnpm fetch`) chmod bins so the store is never left with `0o644` bins.
