### Verify latest release

- [x] I verified that the issue exists in the latest pnpm release

### pnpm version

11.7.0

### Which area(s) of pnpm are affected? (leave empty if unsure)

bin linking, global virtual store

### Link to the code that reproduces this issue or a replay of the bug

https://github.com/astegmaier/playground-pnpm-gvs-bin-bug

### Reproduction steps

Deterministic and organic (no `chmod`, no `pnpm fetch`) on Linux, WSL, Docker, and macOS.
Clone the repo and run `./repro.sh` (or `./docker-repro.sh`). It models a real CI flow:
`yarn install` bakes a `node_modules`, then `pnpm install` runs over it with a cold global
virtual store.

#### `pnpm-workspace.yaml`

```yaml
packages: []
enableGlobalVirtualStore: true
preferSymlinkedExecutables: true     # .bin/<name> becomes a symlink to the store bin source
publicHoistPattern:
  - '@types/*'                       # routes root bin-linking through linkBinsOfImporter
optimisticRepeatInstall: false       # forces the cold re-import (reused 0)
packageImportMethod: hardlink        # store bin shares the 0o644 CAFS inode (holds on macOS/CoW too)
storeDir: .pnpm/store
```

#### Steps

```bash
# 1. Bake a yarn node_modules (yarn 4, nodeLinker: node-modules). This yields real package
#    dirs and .bin/<name> -> ../<pkg>/<bin> symlinks (executable). (Models the CI build
#    agent's VHD, which is baked from a branch that runs `yarn install`.)
#    package.json: { "packageManager": "yarn@4.12.0", "dependencies": { lage, rumdl, typescript } }
yarn install

# 2. Switch to pnpm and install over the yarn node_modules with a COLD store. The PR branch
#    has a committed pnpm-lock.yaml and no yarn.lock; node_modules persists; no pnpm store
#    exists yet.
rm -f .yarnrc.yml yarn.lock
# package.json: { "packageManager": "pnpm@11.7.0", ...same deps... }  + committed pnpm-lock.yaml
pnpm install --no-frozen-lockfile

# Result:
stat -c '%a' "$(readlink -f node_modules/.bin/lage)"   # -> 644 (early-return, never chmod-ed)
stat -c '%a' "$(readlink -f node_modules/.bin/tsc)"    # -> 755 (typescript publishes 0o755)
node_modules/.bin/lage --help                          # -> sh: lage: Permission denied (exit 126)
```

### Actual behavior

`node_modules/.bin/lage` (and `rumdl`, `lage-server`) are symlinks whose target in the store is
`0o644`, so executing them fails — while the same `pnpm install` correctly leaves `tsc` (a
`0o755`-published bin) executable:

```
$ stat -c '%a' "$(readlink -f node_modules/.bin/lage)"
644
$ node_modules/.bin/lage --help
sh: 1: lage: Permission denied   # exit 126
```

### Describe the Bug

`linkBin` in `@pnpm/bins.linker` (`bins/linker/src/index.ts`) has a fast-path:

```ts
const stat = await fs.lstat(externalBinPath)
if (stat.isSymbolicLink()) {
  const target = await fs.readlink(externalBinPath)
  if (target === cmd.path || path.resolve(binsDir, target) === path.resolve(cmd.path)) {
    return   // returns BEFORE ensureExecutable()
  }
}
```

The match is **lexical** — `path.resolve` normalizes the path but does **not** resolve symlinks,
so it never sees that the matched path is a symlink into a `0o644` store bin. It returns
**before** `ensureExecutable()` → `bin-links` `fixBin` → `chmod(0o755)`.

When `pnpm install` runs over a pre-existing **yarn** `node_modules` (real dirs +
`.bin/<name> -> ../<pkg>/<bin>` symlinks) with a **cold** global virtual store:

1. pnpm imports `lage` into the cold store at its published **`0o644`** mode and converts
   `node_modules/lage` into a store symlink.
2. The pre-existing yarn `.bin/lage` (`../lage/dist/lage.js`) now resolves *through* that store
   symlink to the `0o644` store bin, and `path.resolve(binsDir, '../lage/dist/lage.js')` lexically
   equals `cmd.path` (`<repo>/node_modules/lage/dist/lage.js`) — so `linkBin` **early-returns** and
   never chmods. The bin stays `0o644`.

A package published with a `0o755` bin (`typescript`) is immune — the cold import is already
`0o755`. A package whose `.bin` does **not** pre-exist matching `cmd.path` (it gets created fresh)
runs `ensureExecutable` and is fine. The bug needs a **pre-existing matching `.bin` symlink + a
`0o644` store bin**, which is exactly the yarn→pnpm-over-cold-store transition.

This was confirmed on a real CI build by instrumenting pnpm's `linkBin`:

```
ENTRY name=lage SYMLINK rawtarget=../lage/dist/lage.js tgtmode=644 MATCH=YES cmd.path=.../node_modules/lage/dist/lage.js
EARLY_RETURN_symlink name=lage targetMode=644          # ensureExecutable NEVER called
ENTRY name=tsc  exists=NO(ENOENT) cmd.path=.../.cache/pnpm/store/...   # created fresh -> ensureExecutable -> 755
```

Under the global virtual store, `.bin/<name>` is a symlink to the store bin, so the kernel execs
the **target**; the target's missing `+x` is what produces `Permission denied`. (Without
`preferSymlinkedExecutables`, pnpm writes a cmd-shim *script* run via `node`, which hides the bug.)

### Expected Behavior

Every linked bin is executable after `pnpm install`, regardless of whether `.bin/<name>` already
existed. Fix: re-assert executability on `linkBin`'s early-return path — before returning, if the
target lacks `+x`, run `ensureExecutable`. (The comparison being lexical, not realpath, is the
underlying flaw.)

### Which Node.js version are you using?

24.x

### Which operating systems have you used?

- [x] macOS
- [ ] Windows
- [x] Linux

### If your OS is a Linux based, which one it is? (Include the version if relevant)

Debian 12 (container) / Ubuntu 22.04 (Azure 1ES), ext4/overlayfs. Also reproduces on macOS (APFS).
