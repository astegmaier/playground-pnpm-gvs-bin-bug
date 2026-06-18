# pnpm GVS: `pnpm install` over a yarn `node_modules` leaves cached bins non-executable

Under `enableGlobalVirtualStore`, running `pnpm install` over a **pre-existing yarn
`node_modules`** with a **cold pnpm store** leaves some `node_modules/.bin/` entries
**non-executable**, so running them dies with:

```
sh: 1: lage: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

This repro is **deterministic, organic (no manual `chmod`, no `pnpm fetch`), and
cross-platform** (Linux, WSL, Docker, **and macOS**). It mirrors the office-bohemia /
Microsoft Loop CI exactly. Run `./repro.sh`.

## What the office-bohemia PR build actually does

(`azure/build-pipelines/pr-build.yaml`, verified by instrumenting a real CI build —
build 50407412 — and reading the install log.)

1. **The agent VHD is baked from `master`** (`pr-build-create-managed-image.yaml` →
   `install.yaml` → `install-deps.yaml`). On `master`, `install-deps.yaml` runs
   **`yarn install`** (`.yarnrc.yml: nodeLinker: node-modules, nmMode: classic`). So the
   agent starts with a **yarn `node_modules`**: real package dirs and
   `.bin/<name> -> ../<pkg>/<bin>` symlinks (executable).
2. **The PR build checks out the PR branch** with `checkout: none` + a VHD-mounted clone
   (`checkout-vhd.yaml`). `git checkout --force` only touches tracked files, and
   `node_modules` is gitignored — so the **yarn `node_modules` PERSISTS**. The PR branch
   has a committed **`pnpm-lock.yaml`** and **no `yarn.lock`**. There is **no pnpm store**
   yet (yarn never populated one) → **cold**.
3. **`pnpm install --no-frozen-lockfile`** then runs over that yarn `node_modules` with a
   cold global virtual store. CI shows `Lockfile is up to date, resolution step is
   skipped` and `reused 0` / `+4888` (every package imported fresh).

The confirmed pre-install snapshot from CI:

```
[SNAP] node_modules/.yarn-state.yml (yarn marker): YES     # it's a yarn node_modules
[SNAP] node_modules/lage: REALDIR                          # yarn real dir
[SNAP] .bin/lage: SYMLINK rawtarget=../lage/dist/lage.js mode=777 exec=Y   # yarn .bin, executable
[SNAP] pnpm store (.cache/pnpm/store) exists: NO           # COLD store
[SNAP] pnpm-lock.yaml: YES; yarn.lock: NO                  # PR branch state
```

## TL;DR of the bug

`linkBin` (`@pnpm/bins.linker`, `bins/linker/src/index.ts`) has a fast-path:

```ts
const stat = await fs.lstat(externalBinPath)
if (stat.isSymbolicLink()) {
  const target = await fs.readlink(externalBinPath)
  if (target === cmd.path || path.resolve(binsDir, target) === path.resolve(cmd.path)) {
    return   // <-- returns BEFORE ensureExecutable()/fixBin
  }
}
```

The comparison is **lexical** (`path.resolve` normalizes a path but does **not** resolve
symlinks). During the PR install, pnpm imports `lage` into the cold store at its published
**`0o644`** mode and converts `node_modules/lage` into a store symlink. The **yarn**
`.bin/lage` symlink (`../lage/dist/lage.js`) now resolves *through* that store symlink to
the `0o644` store bin — and `path.resolve(binsDir, '../lage/dist/lage.js')` lexically equals
`cmd.path` (`<repo>/node_modules/lage/dist/lage.js`). So `linkBin` **early-returns before
`ensureExecutable()`**, the `chmod(0o755)` never happens, and the bin stays `0o644`.

CI proof (build 50407412 install log):

```
[BIN-DIAG] ENTRY name=lage SYMLINK rawtarget=../lage/dist/lage.js tgtmode=644 MATCH=YES cmd.path=.../node_modules/lage/dist/lage.js
[BIN-DIAG] EARLY_RETURN_symlink name=lage targetMode=644            # ensureExecutable NEVER called
[BIN-DIAG] ENTRY name=tsc  exists=NO(ENOENT) cmd.path=.../.cache/pnpm/store/...   # tsc: no match -> created + chmod -> 755
```

With the global virtual store, `.bin/<name>` is a symlink whose target is the store bin, and
the kernel execs that **target** — so its missing `+x` produces `Permission denied`. (Without
`preferSymlinkedExecutables`, pnpm writes a cmd-shim *script* run via `node`, hiding the bug.)

### Why these specific packages

| Package | Published bin mode | In CI | Why |
| --- | --- | --- | --- |
| `lage`, `rumdl`, `storywright`, depVis | `0o644` (non-exec) | **non-executable** | cold import = `0o644`; yarn `.bin` matches cmd.path → `linkBin` early-returns → never chmod-ed |
| `typescript` (`tsc`/`tsserver`), `eslint` | `0o755` (exec) | executable | cold import already `0o755`; immune regardless of the early-return |

The office-bohemia affected set all declare platform `optionalDependencies` (`lage`→`fsevents`,
`rumdl`→`@rumdl/cli-*`, …); that correlates because such packages are re-imported in a way that
keeps the yarn `.bin` matching, but the **root cause is the lexical early-return over a `0o644`
store bin**, which this repro isolates with `lage`/`rumdl` (affected) and `typescript` (immune).

## Reproduce it

```bash
# Node 18+ ships corepack, which fetches the pinned yarn@4.12.0 and pnpm@11.7.0.
./repro.sh
```

…or run the three steps yourself (exactly what `repro.sh` does, and what ISSUE.md lists):

```bash
rm -rf .pnpm .yarn node_modules     # reset
corepack yarn@4.12.0 install        # Step 1: bake a yarn node_modules
corepack pnpm@11.7.0 install        # Step 2: pnpm install over it, cold store
node_modules/.bin/lage --help       # -> sh: lage: Permission denied
```

Expected tail of `./repro.sh`:

```
   lage=644  rumdl=644   (... NOT executable)
   tsc=755   (typescript publishes its bin 0o755 -> immune)
...
FAIL: 3 bin(s) not executable — bug reproduced
$ node_modules/.bin/lage --help
repro.sh: line 61: node_modules/.bin/lage: Permission denied   # exit 126 on Linux/CI
```

### Docker (clean isolated Linux matching CI)

```bash
./docker-repro.sh
```

### What the steps do (no `chmod`, no `pnpm fetch`)

1. **VHD bake** — `corepack yarn@4.12.0 install`. The committed `.yarnrc.yml` pins
   `nodeLinker: node-modules`, so yarn produces a real `node_modules` (real dirs +
   executable `.bin/<name> -> ../<pkg>/<bin>` symlinks) — what the CI agent's VHD caches.
2. **PR build** — `corepack pnpm@11.7.0 install`. The committed `pnpm-lock.yaml` is
   up to date and no pnpm store exists yet (cold). pnpm imports over the yarn
   `node_modules`; `lage`/`rumdl` come out `0o644` (linkBin early-return), `typescript`
   stays `0o755`.

`package.json` has **no `packageManager` field**, so `corepack yarn@4.12.0` / `corepack
pnpm@11.7.0` each run the requested version without the two fighting over the field.

`check-bins.sh` follows each `.bin` symlink to its **target** and checks the exec bit
(`ls -l node_modules/.bin` is misleading — a symlink's own mode is always `lrwxrwxrwx`).

## Config (`pnpm-workspace.yaml`)

> In pnpm 11, only auth/registry come from `.npmrc`; everything else must be in
> `pnpm-workspace.yaml` (<https://pnpm.io/settings>). All values below match office-bohemia.

| Setting | Why |
| --- | --- |
| `enableGlobalVirtualStore: true` | The bug only exists in the GVS symlink layout. Must be explicit — pnpm auto-disables it in CI, so office-bohemia sets it. |
| `preferSymlinkedExecutables: true` | Makes `.bin/<name>` a symlink to the store bin (so the target's `+x` matters). Without it the cmd-shim script hides the bug. |
| `publicHoistPattern: ['@types/*']` | **Required.** Routes root bin-linking through `linkBinsOfImporter` (node_modules-route `cmd.path`) so the early-return lexically matches the yarn `.bin` symlink. |
| `optimisticRepeatInstall: false` | Stops pnpm short-circuiting; forces the cold re-import (`reused 0`) that yields the `0o644` store bins. |
| `packageImportMethod: hardlink` | The store bin shares the CAFS inode; forces hardlink even on CoW filesystems (APFS/Btrfs/XFS) so the bug holds on macOS too. |
| `storeDir/cacheDir/stateDir: .pnpm/...` | Repo-local, gitignored pnpm state — guaranteed clean, isolated, same-filesystem (required for hardlink import). |

## Workaround

A `postinstall` that walks `node_modules/.bin` and chmods any entry whose **target** lacks `+x`,
using `fs.statSync` + `fs.chmodSync` (both follow the symlink). office-bohemia ships this as
`ensureBinShimsExecutable()` in `common/scripts/postinstall.js`. Do **not** use `fs.lstatSync` —
it reads the symlink's own `0o777` mode and the check never fires.

## Proper fix (upstream pnpm)

Re-assert executability on `linkBin`'s early-return path: before returning, if the target lacks
`+x`, run `ensureExecutable`. The comparison being lexical (not realpath) is the underlying flaw —
the early-return can't see that the matched path is a symlink into a `0o644` store bin.
