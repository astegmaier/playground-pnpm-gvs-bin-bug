# pnpm GVS: `pnpm install` leaves a cached `node_modules/.bin/<name>` non-executable

Under `enableGlobalVirtualStore`, a `pnpm install` over a **cached `node_modules`** and a
**cold store** leaves some `node_modules/.bin/` entries **non-executable**, so running them
dies with:

```
sh: 1: lage: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

This repro is **deterministic, fully organic (no manual `chmod`), and cross-platform**
(Linux, WSL, Docker, **and macOS**). Run `./repro.sh`.

## TL;DR of the bug

`linkBin` (in `@pnpm/bins.linker`) has a fast-path at the top:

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
symlinks). When `.bin/<name>` already exists and its link target lexically matches `cmd.path`,
`linkBin` returns **before** `ensureExecutable()` (which calls `bin-links`' `fixBin` to
`chmod(0o755)` the bin source in the store). If that store bin is `0o644`, it **stays** `0o644`
and the install still exits 0.

With the global virtual store, `.bin/<name>` is a **symlink** whose target is the bin source in
the store, and the kernel execs that **target** — so its missing `+x` is what produces
`Permission denied`. (Without `preferSymlinkedExecutables`, pnpm writes a cmd-shim *script* that
runs the target via `node`, needing no `+x`, which hides the bug.)

### The three ingredients

1. **A `0o644` store bin.** Many packages publish their bin non-executable; only `fixBin` ever
   makes them `+x`. A **cold store** repopulated by `pnpm fetch` keeps the published `0o644` mode
   — **`pnpm fetch` never chmods bins, only `linkBin` does.** This is the organic source of the
   `0o644` store bin, with no manual `chmod` (the repro's Step 2).
2. **A pre-existing `.bin/<name>`** pointing at that store bin — i.e. a `node_modules` cached from
   an earlier build. A truly fresh `node_modules` does **not** reproduce: `.bin/<name>` doesn't
   exist yet, so `linkBin` creates it *and* runs `ensureExecutable` → `0o755`.
3. **`publicHoistPattern` set** (office-bohemia uses `['@types/*']`). This routes the **root**
   project's bin-linking through `linkBinsOfImporter`, whose `cmd.path` is the **node_modules-route**
   path (`<repo>/node_modules/<pkg>/<bin>`) — exactly what the persisted `.bin/<name>` symlink
   (`../<pkg>/<bin>`) resolves to lexically, so the early-return **matches**. Without it, pnpm
   takes the `linkBinsOfPackages` branch whose `cmd.path` is the **store-direct** path; that does
   **not** match the `.bin` shim, so `linkBin` re-links and chmods to `0o755`, hiding the bug.

## Reproduce it

```bash
# One-time: Node 18+ provides corepack, which provisions the pinned pnpm@11.7.0.
corepack enable          # on WSL/Linux you may need: sudo corepack enable
./repro.sh
```

Expected tail:

```
   lage=644  rumdl=644  (cached -> still NOT executable)
   prettier=755  (new in PR -> correctly executable)
...
FAIL: 3 bin(s) not executable — bug reproduced
   >>> 'lage' failed with exit 126 — the 'sh: 1: lage: Permission denied' CI failure <<<
```

### Docker (clean isolated Linux matching CI)

```bash
./docker-repro.sh
```

Builds a Node 24 + pnpm 11.7.0 Linux image and runs `repro.sh` inside it — a disposable
environment that won't touch any store on your host.

### What `repro.sh` does (no `chmod` anywhere)

1. **Master build** — `pnpm install` with `{lage, rumdl}`. `.bin/*` are created fresh, so
   `ensureExecutable`/`fixBin` runs → store bins `0o755`. This is the build whose `node_modules`
   CI caches.
2. **Model the CI cache topology** — copy `node_modules` aside (the warm cache), delete the store
   (a cache **miss** → cold), and run **`CI=true pnpm fetch`** to repopulate it. Fetched bins keep
   their published **`0o644`** mode. Restore the cached `node_modules` on top of the now-`0o644`
   store.
3. **PR build** — `pnpm install` with `{lage, rumdl, prettier}` (the PR adds `prettier`):
   - `lage`/`rumdl`: cached `.bin` matches `cmd.path` → `linkBin` **early-returns** → stays `0o644`.
   - `prettier`: brand-new bin → `linkBin` creates it *and* runs `ensureExecutable` → `0o755`.
   - The **same install** fixes the new bin but not the cached ones — proving the early-return is
     the culprit.

`check-bins.sh` follows each `.bin` symlink to its **target** and checks the exec bit
(`ls -l node_modules/.bin` is misleading — a symlink's own mode is always `lrwxrwxrwx`).

## Relationship to office-bohemia / CI

On office-bohemia CI (Linux 1ES agents, GVS enabled), the affected bins are exactly the packages
that declare **platform `optionalDependencies`** — `lage`→`fsevents`, `rumdl`→`@rumdl/cli-*`,
`storywright`, `@1js/oscui-dependency-visualizer` — while `prettier`/`typescript`/`eslint` are
fine. That correlation falls out of the same mechanism: on a cold store, packages **with**
`optionalDependencies` are re-imported in a way that keeps their cached `.bin` valid (so `linkBin`
early-returns over the `0o644` bin), whereas the others get re-linked from scratch (and chmod-ed
to `0o755`). This repro isolates the underlying `linkBin` early-return with `lage`/`rumdl` and a
new-vs-cached contrast (`prettier`), which is OS-agnostic and needs only a tiny dependency set.

## Config (`pnpm-workspace.yaml`)

> In pnpm 11, only auth/registry come from `.npmrc`; everything else must be in
> `pnpm-workspace.yaml` (<https://pnpm.io/settings>).

| Setting | Why |
| --- | --- |
| `enableGlobalVirtualStore: true` | The bug only exists in the GVS symlink layout. Must be explicit — pnpm auto-disables it in CI. |
| `preferSymlinkedExecutables: true` | Makes `.bin/<name>` a symlink to the store bin (so the target's `+x` matters). Without it the cmd-shim script hides the bug. Do **not** use `nodeLinker: hoisted` — it bypasses GVS. |
| `publicHoistPattern: ['@types/*']` | **Required.** Routes root bin-linking through `linkBinsOfImporter` (node_modules-route `cmd.path`) so the early-return lexically matches the cached `.bin` shim. office-bohemia's real value. |
| `packageImportMethod: hardlink` | The store bin shares the CAFS inode; forces hardlink even on CoW filesystems (APFS/Btrfs/XFS) so the bug holds on macOS too. |
| `confirmModulesPurge: false` | Lets `pnpm fetch` run non-interactively. |
| `storeDir/cacheDir/stateDir: .pnpm/...` | Repo-local, gitignored pnpm state. `rm -rf .pnpm node_modules` = guaranteed clean, isolated start; in-repo store is same-filesystem (required for hardlink import). |

## Workaround

A `postinstall` that walks `node_modules/.bin` and chmods any entry whose **target** lacks `+x`,
using `fs.statSync` + `fs.chmodSync` (both follow the symlink). office-bohemia ships this as
`ensureBinShimsExecutable()` in `common/scripts/postinstall.js`. Do **not** use `fs.lstatSync` —
it reads the symlink's own `0o777` mode and the check never fires.

## Proper fix (upstream pnpm)

Re-assert executability on `linkBin`'s early-return path: before returning, if the target lacks
`+x`, run `ensureExecutable`. This keeps the early-return cheap for already-correct bins but never
leaves a non-runnable one. (The comparison being lexical, not realpath, is the underlying flaw —
the early-return can't see that the matched path is a symlink into a `0o644` store bin.)
Alternatively, make the store-seeding path (`pnpm fetch`) chmod bins so the store never holds a
`0o644` bin.
