### Verify latest release

- [x] I verified that the issue exists in the latest pnpm release

### pnpm version

11.7.0

### Which area(s) of pnpm are affected? (leave empty if unsure)

bin linking, global virtual store

### Link to the code that reproduces this issue or a replay of the bug

https://github.com/astegmaier/playground-pnpm-gvs-bin-bug

### Reproduction steps

Deterministic and fully organic (no manual `chmod`) on Linux, WSL, Docker, and macOS.
Clone the repo and run `./repro.sh` (or `./docker-repro.sh`). The mechanism:

#### `pnpm-workspace.yaml`

```yaml
packages: []
enableGlobalVirtualStore: true
preferSymlinkedExecutables: true     # .bin/<name> becomes a symlink to the store bin source
publicHoistPattern:
  - '@types/*'                       # routes root bin-linking through linkBinsOfImporter
packageImportMethod: hardlink        # store bin shares the 0o644 CAFS inode (holds on macOS/CoW too)
confirmModulesPurge: false
storeDir: .pnpm/store
```

#### Steps

```bash
# 1. Master build. With a fresh node_modules, .bin/<name> does not exist yet, so linkBin
#    creates it AND runs ensureExecutable -> fixBin -> chmod(0o755). All bins executable.
#    (This is the build whose node_modules CI caches.)
printf '{"dependencies":{"lage":"2.15.9","rumdl":"0.2.4"}}' > package.json   # + name/packageManager
pnpm install

# 2. Model the CI cache topology: node_modules is cached, but the pnpm store is a SEPARATE
#    cache that missed (cold). A cold store is repopulated by fetching every package fresh,
#    and `pnpm fetch` writes the bins at their PUBLISHED 0o644 mode -- it never chmods (only
#    linkBin's ensureExecutable does). This is the organic source of the 0o644 store bin.
cp -a node_modules node_modules.cache
rm -rf .pnpm/store node_modules
CI=true pnpm fetch                       # store lage bin is now 0o644
rm -rf node_modules && mv node_modules.cache node_modules

# 3. PR build: pnpm install over (cached node_modules + cold 0o644 store). package.json gains
#    one new dependency (the PR diff).
printf '{"dependencies":{"lage":"2.15.9","rumdl":"0.2.4","prettier":"3.3.3"}}' > package.json
pnpm install

# Result:
stat -c '%a' "$(readlink -f node_modules/.bin/lage)"      # -> 644 (cached: linkBin early-returned)
stat -c '%a' "$(readlink -f node_modules/.bin/prettier)"  # -> 755 (new bin: ensureExecutable ran)
node_modules/.bin/lage --help                             # -> sh: lage: Permission denied (exit 126)
```

### Actual behavior

`node_modules/.bin/lage` (and `rumdl`, `lage-server`) are symlinks whose target in the store is
`0o644`, so executing them fails — even though the *same* `pnpm install` correctly made the
brand-new `prettier` bin `0o755`:

```
$ stat -c '%a' "$(readlink -f node_modules/.bin/lage)"
644
$ node_modules/.bin/lage --help
sh: 1: lage: Permission denied   # exit 126
```

### Describe the Bug

`linkBin` in `@pnpm/bins.linker` (`bins/linker/src/index.ts`) has a fast-path at the top:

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
**before** `ensureExecutable()` → `bin-links` `fixBin` → `chmod(0o755)`. So when
`node_modules/.bin/<name>` already exists pointing at the right target, `pnpm install` never
re-asserts the executable bit, and if the store bin is `0o644` at that moment it stays `0o644` —
while the install exits 0.

Three conditions are needed, all present in the repro:

1. **A `0o644` store bin.** A cold store repopulated by `pnpm fetch` keeps the published `0o644`
   mode — `pnpm fetch` never chmods, only `linkBin` does.
2. **A pre-existing `.bin/<name>`** (cached `node_modules`). A fresh `node_modules` does not
   reproduce — `linkBin` creates the bin *and* runs `ensureExecutable` → `0o755` (exactly what
   happens to the new `prettier` bin in the repro).
3. **`publicHoistPattern` set.** It routes the root project through `linkBinsOfImporter`, whose
   `cmd.path` is the **node_modules-route** path (`<repo>/node_modules/<pkg>/<bin>`) that the
   persisted `.bin` symlink (`../<pkg>/<bin>`) lexically resolves to → the early-return matches.
   Without it, pnpm uses the `linkBinsOfPackages` branch whose `cmd.path` is the store-direct
   path; that does **not** match the `.bin` shim, so `linkBin` re-links and chmods to `0o755`,
   hiding the bug.

On a large real workspace (office-bohemia / Microsoft Loop, GVS on Linux 1ES agents) the affected
bins are exactly the packages with platform `optionalDependencies` (`lage`→`fsevents`,
`rumdl`→`@rumdl/cli-*`, `storywright`, …) while `prettier`/`typescript`/`eslint` are fine —
because on a cold store, `optionalDependencies` packages are re-imported in a way that keeps their
cached `.bin` valid (early-return over the `0o644` bin), whereas the rest are re-linked from
scratch (chmod-ed to `0o755`).

Under the global virtual store, `.bin/<name>` is a symlink to the store bin, so the kernel execs
the **target**; the target's missing `+x` is what produces `Permission denied`. (Without
`preferSymlinkedExecutables`, pnpm writes a cmd-shim *script* run via `node`, which hides the bug.)

### Expected Behavior

Every linked bin is executable after `pnpm install`, regardless of whether `.bin/<name>` already
existed. Fix: re-assert executability on `linkBin`'s early-return path — before returning, if the
target lacks `+x`, run `ensureExecutable`. (Or make `pnpm fetch` chmod bins so the store never
holds a `0o644` bin.)

### Which Node.js version are you using?

24.x

### Which operating systems have you used?

- [x] macOS
- [ ] Windows
- [x] Linux

### If your OS is a Linux based, which one it is? (Include the version if relevant)

Debian 12 (container) / Ubuntu 22.04 (Azure 1ES), ext4/overlayfs. Also reproduces on macOS (APFS).
