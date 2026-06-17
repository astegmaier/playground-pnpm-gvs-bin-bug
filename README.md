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
pnpm install
./check-bins.sh        # follows each .bin symlink to its TARGET and checks the exec bit
```

`check-bins.sh` resolves the symlink target (not the link itself -- `ls -l node_modules/.bin`
is misleading because the link is always `lrwxrwxrwx`) and fails if any target lacks `+x`.

To hunt the race across many cold-store installs:

```bash
./test-install.sh 50   # 50 iterations, fresh throwaway store each time
```

### Important: the store must be COLD each iteration

Once `fixBin` flips a bin's shared CAFS inode to `0o755`, the global store keeps `0o755`
forever, so a warm store hides the bug. `test-install.sh` uses a fresh `--store-dir` per
iteration for this reason. (This is also why a warm CI cache -- e.g. office build 50367605 --
passes while a colder one fails.)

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
