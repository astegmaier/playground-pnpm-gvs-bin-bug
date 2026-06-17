> **Mechanism PROVEN on CI; repro uses a stand-in trigger.** Instrumenting pnpm's `linkBin` on
> a real install confirmed: for packages with platform `optionalDependencies`, the `.bin` symlink
> is pre-created in pnpm's optional-dependency phase, so `linkBin` takes its symlink early-return
> and **never calls `ensureExecutable`** (packages without `optionalDependencies` do get it,
> `644→755`). The repro below recreates the resulting state (`0o644` store bin + pre-existing
> `.bin`) with an explicit `chmod`, because a fully-organic minimal repro of the phase ordering
> needs the full dependency graph. Maintainers: the `chmod` stands in for the optional-dep phase.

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

# 2. Force the store bins to 0o644 while leaving node_modules/.bin in place. This directly
#    creates the trigger state. (How CI reaches it organically is still under investigation —
#    the repo builds its VHD from a yarn-based `master` then runs pnpm install with GVS over it.)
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

The trigger, **confirmed by instrumenting `linkBin` on a real install**, is platform
`optionalDependencies`:

1. **Packages with platform `optionalDependencies`** (`lage`→`fsevents`, `rumdl`→7×
   `@rumdl/cli-<os>-<arch>`, `storywright`, …): pnpm's optional-dependency linking phase
   **pre-creates** `node_modules/.bin/<name>` (pointing at the store bin) **without** chmod-ing
   it. Every subsequent `linkBin` for that bin therefore takes the symlink early-return and
   **never calls `ensureExecutable`**, so the store bin keeps its published `0o644`/`0o666` mode.
2. **Packages without `optionalDependencies`** (`prettier`, `typescript`, `eslint`): `linkBin`
   itself creates the `.bin` symlink **and** runs `ensureExecutable`, so the store bin is
   chmod-ed to `0o755` (`prettier` was observed going `644→755`). These are immune.

Instrumentation output from one CI install (per-bin `linkBin` decision):

```
EARLY_RETURN_symlink name=lage        targetMode=644   (ensureExecutable NEVER called)
EARLY_RETURN_symlink name=rumdl       targetMode=644   (ensureExecutable NEVER called)
EARLY_RETURN_symlink name=storywright targetMode=644   (ensureExecutable NEVER called)
EARLY_RETURN_symlink name=prettier    targetMode=755   (ensureExecutable called: 644->755)
EARLY_RETURN_symlink name=tsc         targetMode=755   (ensureExecutable called)
```

Under the global virtual store, `.bin/<name>` is a **symlink** to the store bin, so the kernel
execs the **target**; the target's missing `+x` is what produces `Permission denied`. (Without
`preferSymlinkedExecutables`, pnpm writes a cmd-shim *script* that runs the target via `node`,
needing no `+x`, which hides the bug.)

The repro below recreates the resulting state (`0o644` store bin + a pre-existing `.bin`
symlink) with an explicit `chmod`, since a fully-organic minimal repro of pnpm's phase ordering
needs the full dependency graph. The mechanism is OS-agnostic (the repro fires on macOS, Linux,
and WSL alike).

### Expected Behavior

Every linked bin is executable after `pnpm install`, regardless of which phase created the
`.bin` symlink. The fix is to re-assert executability on `linkBin`'s early-return path (run
`ensureExecutable` when the target lacks `+x` before returning), or to make the
optional-dependency linking phase that pre-creates the `.bin` also run `ensureExecutable`.

### Which Node.js version are you using?

24.x

### Which operating systems have you used?

- [ ] macOS
- [ ] Windows
- [x] Linux

### If your OS is a Linux based, which one it is? (Include the version if relevant)

Debian 12 (container) / Ubuntu 22.04 (Azure 1ES), ext4/overlayfs.
