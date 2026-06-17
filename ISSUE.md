### Verify latest release

- [x] I verified that the issue exists in the latest pnpm release

### pnpm version

11.7.0

### Which area(s) of pnpm are affected? (leave empty if unsure)

bin linking, global virtual store

### Link to the code that reproduces this issue or a replay of the bug

https://github.com/astegmaier/playground-pnpm-gvs-bin-bug

### Reproduction steps

Deterministic on Linux. From any host with Docker: `./docker-repro.sh`. The 3 steps it runs:

#### `pnpm-workspace.yaml`

```yaml
packages: []
enableGlobalVirtualStore: true
preferSymlinkedExecutables: true   # .bin/<name> becomes a symlink to the store bin source
packageImportMethod: hardlink
```

#### `package.json`

```json
{
  "dependencies": {
    "lage": "2.15.9",
    "rumdl": "0.2.4",
    "storywright": "0.0.27-storybook7.9",
    "prettier": "3.3.3"
  }
}
```

(All four publish their bin file at mode `0o644` — the defining property of an affected package.)

```bash
# 1. Normal install: .bin/<name> is created fresh, so ensureExecutable/fixBin runs and the
#    store bin becomes 0o755. (Represents the build that saves the cached node_modules.)
pnpm install

# 2. Reset the store bins to 0o644 while leaving node_modules/.bin in place. This is the
#    on-disk state CI produces when it restores an independently-cached pnpm store that was
#    seeded by `pnpm fetch` (which leaves bins 0o644) underneath a cached node_modules:
for b in node_modules/.bin/*; do chmod 644 "$(readlink -f "$b")"; done

# 3. Incremental install: linkBin early-returns (the .bin symlink already points at the
#    target) and never re-runs ensureExecutable, so the bin stays 0o644.
pnpm install

# The bin is now non-executable:
stat -c '%a' "$(readlink -f node_modules/.bin/lage)"   # -> 644
node_modules/.bin/lage --help                          # -> sh: lage: Permission denied (exit 126)
```

### Actual behavior

`node_modules/.bin/lage` is a symlink whose target in the store is `0o644`, so executing it
fails:

```
$ stat -c '%a' "$(readlink -f node_modules/.bin/lage)"
644
$ node_modules/.bin/lage --help
sh: 1: lage: Permission denied   # exit 126
```

### Describe the Bug

`linkBin` in `@pnpm/bins.linker` (`bins/linker/src/index.ts`) has a fast-path at the top:

```ts
// Skip if the existing bin already references the correct target.
const stat = await fs.lstat(externalBinPath)
if (stat.isSymbolicLink()) {
  const target = await fs.readlink(externalBinPath)
  if (target === cmd.path || path.resolve(binsDir, target) === path.resolve(cmd.path)) {
    return   // returns BEFORE ensureExecutable()
  }
}
```

It returns **before** `ensureExecutable()` → `bin-links` `fixBin` → `chmod(0o755)`. So when
`node_modules/.bin/<name>` already exists pointing at the correct target, `pnpm install` never
re-asserts the executable bit. If the target — the package's bin file in the global virtual
store — is non-executable at that moment, it stays non-executable, and the install still
succeeds.

Both conditions arise naturally with the global virtual store on Linux:

1. **The store bin is `0o644`.** `pnpm fetch` (used to pre-seed stores in CI/VHD images)
   populates the store **without** linking or chmod-ing bins. Packages that publish their bin
   at `0o644` (`lage`, `rumdl`, `storywright`, `prettier`, …) rely entirely on `fixBin` for
   `+x`; packages published `0o755` (`typescript`, `eslint`) are immune.
2. **`.bin/<name>` already exists.** CI does incremental installs and caches the pnpm store
   and `node_modules` independently. Restoring a `pnpm fetch`-seeded (`0o644`) store cache
   under a `node_modules` cache whose `.bin` symlinks already exist is exactly the early-return
   precondition.

Under the global virtual store, `.bin/<name>` is a **symlink** to the store bin, so the kernel
execs the **target**; the target's missing `+x` is what produces `Permission denied`. (Without
`preferSymlinkedExecutables`, pnpm writes a cmd-shim *script* that runs the target via `node`,
needing no `+x`, which hides the bug.)

This does **not** reproduce on a cold store (fresh `node_modules`): `.bin/<name>` doesn't exist
yet, the early-return doesn't fire, `fixBin` runs, and bins come out `0o755`. It needs the
incremental/cached state. It also does not reproduce on macOS/Windows (reflink/copy import) —
hence the Docker-based repro.

### Expected Behavior

Every linked bin is executable after `pnpm install`, regardless of the store bin's current mode
or whether `.bin/<name>` already exists. The fix is to re-assert executability on the
early-return path (run `ensureExecutable` when the target lacks `+x` before returning), or to
ensure the store-seeding path (`pnpm fetch`) leaves bins executable.

### Which Node.js version are you using?

24.x

### Which operating systems have you used?

- [ ] macOS
- [ ] Windows
- [x] Linux

### If your OS is a Linux based, which one it is? (Include the version if relevant)

Debian 12 (container) / Ubuntu 22.04 (Azure 1ES), ext4/overlayfs.
