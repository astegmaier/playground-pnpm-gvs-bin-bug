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

The two conditions the bug needs:

- **The store bin is `0o644`.** Many popular packages publish their bin at `0o644`
  (`lage`, `rumdl`, `storywright`, `prettier`, …); only `fixBin` ever makes them `+x`.
  Packages that publish their bin `0o755` (`typescript`, `eslint`) are immune. *(How a store
  bin ends up `0o644` while `.bin` already points at it on CI is still under investigation —
  `repro.sh` creates this state with an explicit `chmod`; see the status note below.)*
- **`.bin/<name>` already exists** pointing at that store bin — so `linkBin` takes the
  early-return and never runs `ensureExecutable`. This happens with incremental/cached installs
  where `node_modules` persists across runs.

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

### Option A — native (macOS, Linux, or WSL; no Docker)

`repro.sh` runs on any OS — its Step 2 forces the trigger state directly, so the bug fires on
macOS too, not just Linux. From a shell in the repo:

```bash
# One-time: make sure Node + corepack are available (corepack provides the pinned pnpm@11.7.0).
corepack enable     # on WSL/Linux you may need: sudo corepack enable

# In WSL specifically: put the repo on the Linux filesystem (~), NOT on /mnt/c (a Windows
# drive). repro.sh refuses to run from /mnt/* and tells you how to move it.
./repro.sh
```

### Option B — Docker (clean isolated Linux matching CI)

```bash
./docker-repro.sh
```

This builds a Linux image (overlayfs, hard-linked store), pinned to Node 24 + pnpm 11.7.0, and
runs `repro.sh` inside it. Use it when you want a disposable environment that matches CI exactly
(rather than mutating a store on your host).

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

## Where the bug does and doesn't appear

- **Any OS (macOS/Windows/Linux/WSL)** reproduces `repro.sh`, because the mechanism
  (`linkBin`'s early-return skipping `ensureExecutable`) is OS- and filesystem-agnostic once
  the trigger state exists. Step 2 of `repro.sh` creates that state directly with `chmod`, so
  it does not depend on reflink-vs-hardlink import differences.
- **A truly cold store** (fresh `node_modules`, nothing cached): does **not** reproduce —
  `.bin/<name>` doesn't exist yet, so the early-return doesn't fire, `fixBin` runs, and bins
  come out `0o755`. The bug needs `.bin/<name>` to **already exist** pointing at a store bin
  that is **`0o644`**.

> **CI root cause — PROVEN.** Instrumenting pnpm's `linkBin` on a real CI build showed exactly
> this: for packages that declare **platform `optionalDependencies`** (`lage`→`fsevents`,
> `rumdl`→`@rumdl/cli-*`, `storywright`, …), pnpm's optional-dependency linking phase
> **pre-creates** `node_modules/.bin/<name>`, so `linkBin` takes its symlink **early-return and
> never calls `ensureExecutable`** — the store bin stays at its published `0o644`/`0o666` mode.
> Packages without `optionalDependencies` (prettier, typescript, eslint) get `ensureExecutable`
> (observed `644→755`) and are fine. So Step 2's explicit `chmod` is a faithful stand-in for
> "pnpm's optional-dep phase pre-creates the `.bin` over a non-exec store bin". (A fully-organic
> minimal repro of the phase ordering needs the full dependency graph; the `chmod` reproduces
> the resulting state deterministically.)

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
