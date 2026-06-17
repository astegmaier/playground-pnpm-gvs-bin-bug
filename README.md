# `enableGlobalVirtualStore`: bins published without `+x` are linked non-executable on Linux

Under `enableGlobalVirtualStore: true` on **Linux**, a dependency whose bin file is
**published without the executable bit** can end up linked into `node_modules/.bin/`
non-executable, so the first attempt to run it dies with:

```
sh: 1: lage: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

## Why this happens (short version)

With the global virtual store, `node_modules/.bin/<name>` is a **symlink** whose target is
the package's bin file in the store (`<store>/links/<pkg>@<ver>/.../bin.js`). A symlink's own
mode is always `lrwxrwxrwx`, so the thing that must be executable is the **target**.

- Packages that publish their bin **with** `+x` (e.g. `typescript`'s `tsc`, `eslint`) ship a
  `0o755` file -> pnpm stores it as a CAFS *exec* blob -> always runnable. **Immune.**
- Packages that publish their bin **without** `+x` (e.g. `lage`, `rumdl`, `storywright`,
  `prettier`) ship a `0o644` file -> pnpm stores a *non-exec* blob -> the only thing that adds
  `+x` is `linkBin -> ensureExecutable -> bin-links.fixBin`'s `chmod(source, 0o755)`. On Linux
  ext4 the store bin **hardlinks** that `0o644` CAFS blob (`nlink=2`), and under the global
  virtual store that `chmod` is **never applied** (a `linkBin` fast-path early-returns when the
  `.bin` symlink already points at the target), so the bin stays `0o644`. **Affected.**

On **macOS/Windows** pnpm imports via **reflink/copy** (a fresh inode), and the bug does not
occur -- which is why this only reproduces on Linux (and only with a *cold* store; see below).

Full analysis: `office-bohemia/scripts/pnpm-migration/logs/gvs/bin-shim-race-investigation.md`.

## Repro

```bash
./repro.sh             # wipes the repo-local store + node_modules, installs, checks bins
```

or manually:

```bash
rm -rf .pnpm node_modules     # guarantee a COLD store (see below)
pnpm install
./check-bins.sh        # follows each .bin symlink to its TARGET and checks the exec bit
```

`check-bins.sh` resolves the symlink target (not the link itself -- `ls -l node_modules/.bin`
is misleading because the link is always `lrwxrwxrwx`) and fails if any target lacks `+x`.

To loop many cold installs:

```bash
./test-install.sh 50   # 50 iterations, repo-local store wiped before each
```

## Configuration & isolation (`pnpm-workspace.yaml`)

> In pnpm 11, **only auth/registry settings are read from `.npmrc`** — everything below
> **must** live in `pnpm-workspace.yaml` (this is why a `.npmrc` with these keys is silently
> ignored). See <https://pnpm.io/settings>.

| Setting | Why it's required |
| --- | --- |
| `enableGlobalVirtualStore: true` | The bug only exists in the GVS layout. **Must be explicit** — pnpm auto-disables it when it detects CI. |
| `preferSymlinkedExecutables: true` | Makes `.bin/<name>` a **symlink** to the store bin source, so the target's `+x` is what the shell needs. Without it pnpm writes a cmd-shim *script* that runs the target via `node` (no `+x` needed) and the bug is hidden. Do **not** use `nodeLinker: hoisted` — it bypasses GVS entirely. |
| `packageImportMethod: hardlink` | The bug needs the store bin source to share the `0o644` CAFS inode. Forces hardlink even on CoW filesystems (Btrfs/XFS/APFS) where `auto` would reflink into a fresh inode and hide it. |
| `storeDir/cacheDir/stateDir: .pnpm/...` | Redirects **all** pnpm on-disk state into the repo-local, gitignored `.pnpm/`. `rm -rf .pnpm node_modules` then gives a **guaranteed cold store, isolated** from every other pnpm cache on the machine. The GVS virtual store is `<storeDir>/links`, so this captures it too. Keeping the store in-repo also puts it on the **same filesystem** as `node_modules`, which is required for hardlink import (a cross-disk store silently downgrades to copy). |

### Why the store must be COLD

Once `fixBin` (or the workaround) flips a bin's shared CAFS inode to `0o755`, the store keeps
`0o755`, so a warm store hides the bug. Wiping `.pnpm/` before each install guarantees cold.
(This is also why a warm CI cache -- e.g. office build 50367605 -- passes while a colder one
fails.)

## Status

- **Reproduces** on Linux ext4 with a cold store (Azure 1ES `ffx-1es-pool-centralus-*`).
  Confirmed in office-bohemia builds where, with the postinstall chmod workaround disabled,
  `lage` (build 50367603) and `rumdl` (build 50367604) failed with `Permission denied` while a
  warmer-store build (50367605) passed.
- **Does not reproduce** on macOS/Windows (reflink/copy import) or against a warm store.

## Workaround

A `postinstall` that walks `node_modules/.bin` and chmods any entry whose **target** lacks
`+x` (using `fs.statSync` + `fs.chmodSync`, both of which follow the symlink). office-bohemia
ships this as `ensureBinShimsExecutable()` in `common/scripts/postinstall.js`. Do **not** use
`fs.lstatSync` -- that reads the symlink's own `0o777` mode and the check never fires.
