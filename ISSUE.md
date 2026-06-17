### Verify latest release

- [x] I verified that the issue exists in the latest pnpm release

### pnpm version

11.7.0 (also reproduced under 11.5.2 and 11.5.3)

### Which area(s) of pnpm are affected? (leave empty if unsure)

global virtual store, bin linking

### Link to the code that reproduces this issue or a replay of the bug

https://github.com/astegmaier/playground-pnpm-gvs-bin-bug

### Reproduction steps

Linux + ext4 + a **cold** store are required (see "Describe the Bug" for why).

#### `pnpm-workspace.yaml`

```yaml
packages: []
enableGlobalVirtualStore: true
nodeLinker: hoisted          # makes preferSymlinkedExecutables default to true
```

#### `.npmrc`

```ini
prefer-symlinked-executables=true
package-import-method=hardlink   # the default on Linux ext4 (no reflink)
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

(All four publish their bin file at mode `0o644` — that is the defining property of an
affected package.)

```bash
# fresh store each run — a warm store hides the bug
pnpm install --store-dir "$(mktemp -d)"
# .bin/<name> is a symlink; check the TARGET's mode, not the link's:
for b in node_modules/.bin/*; do test -x "$b" || echo "NOT EXECUTABLE: $b"; done
```

### Actual behavior

A subset of the `0o644`-published bins is linked non-executable. `node_modules/.bin/lage`
is a symlink, and its target in the store is `0o644`:

```
$ ls -l node_modules/.bin/lage
lrwxrwxrwx ... node_modules/.bin/lage -> ../lage/dist/lage.js
$ stat -c '%a' "$(readlink -f node_modules/.bin/lage)"
644
$ lage --version
sh: 1: lage: Permission denied      # exit code 126
```

Which bins are affected varies run-to-run (it is a subset of the `0o644`-published bins);
sometimes none are, depending on store warmth and install timing.

### Describe the Bug

With `enableGlobalVirtualStore`, `node_modules/.bin/<name>` is a **symlink** into
`<store>/links/<pkg>@<ver>/.../`, so the executable bit must live on the **target** (the bin
source in the store), not on the link.

A package's bin file gets its executable bit from one of two places:

1. **The published tarball.** If the bin was published `0o755`, pnpm stores it as a CAFS
   *exec* blob and every link is executable. These packages are never affected
   (`typescript`, `eslint`, ...).
2. **`bin-links`' `fixBin`**, invoked by `linkBin` -> `ensureExecutable` as
   `chmod(source, 0o755)`. Packages published `0o644` (`lage`, `rumdl`, `storywright`,
   `prettier`, ...) depend **entirely** on this step.

On Linux ext4, reflinks are unsupported, so `packageImportMethod` falls back to **hardlink**:
the store bin source shares its inode with the CAFS `0o644` blob. `fixBin` must flip that
shared inode to `0o755`. Under the concurrency of a real install this does not reliably take
effect, and the bin is left at `0o644` — so executing the `.bin` symlink yields
`Permission denied` (exit 126).

The defining symptoms:

- **Only bins published without `+x` are ever affected** (confirmed by inspecting tarball
  modes: affected bins are `-rw-r--r--`, immune bins are `-rwxr-xr-x`).
- **Cold store only.** Once `fixBin` flips the shared CAFS inode to `0o755`, the global store
  keeps it; a warm store hides the bug.
- **Linux only.** macOS/Windows import via reflink/copy (a fresh inode, copy-on-write), so the
  store bin never shares the `0o644` CAFS inode and `fixBin` always succeeds. Even forcing
  `package-import-method=hardlink` on macOS yields a fresh inode (`nlink=1`, `0o755`).

Likely-relevant code in `@pnpm/bins.linker` (`bins/linker/src/index.ts`): the
`preferSymlinkedExecutables` branch does `symlinkDir(cmd.path, externalBinPath)` then
`ensureExecutable(cmd.path, 0o755)`, but swallows `ENOENT`/`EISDIR`; and an earlier
fast-path returns before `ensureExecutable` when `.bin/<name>` already points at `cmd.path`.
Either path can leave a `0o644`-published bin non-executable if `fixBin` is skipped or raced.

### Expected Behavior

Every linked bin is executable regardless of the published mode, import method, or store
warmth — i.e. `fixBin`'s `chmod(0o755)` on the bin source is guaranteed to take effect before
the install completes (or the symlink points at an exec-mode store blob).

### Which Node.js version are you using?

24.x

### Which operating systems have you used?

- [ ] macOS
- [ ] Windows
- [x] Linux

### If your OS is a Linux based, which one it is? (Include the version if relevant)

Ubuntu 22.04 (Azure 1ES `ffx-1es-pool-centralus-*`), ext4.
