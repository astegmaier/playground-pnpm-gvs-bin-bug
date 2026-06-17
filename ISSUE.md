### Verify latest release

- [x] I verified that the issue exists in the latest pnpm release

### pnpm version

11.7.0 (also reproduced under 11.5.2 and 11.5.3)

### Which area(s) of pnpm are affected? (leave empty if unsure)

global virtual store, bin linking

### Link to the code that reproduces this issue or a replay of the bug

https://github.com/astegmaier/playground-pnpm-gvs-bin-bug

### Reproduction steps

Linux + a **cold** store are required (see "Describe the Bug" for why).

#### `pnpm-workspace.yaml`

```yaml
packages: []
enableGlobalVirtualStore: true     # must be explicit — pnpm auto-disables it in CI
preferSymlinkedExecutables: true   # .bin/<name> becomes a symlink to the store bin source
packageImportMethod: hardlink      # share the 0o644 CAFS inode (also forces it on CoW FS)
```

> In pnpm 11 these belong in `pnpm-workspace.yaml`, not `.npmrc` — only auth/registry are read
> from `.npmrc`. Do **not** use `nodeLinker: hoisted`: it bypasses the global virtual store, so
> the bin would point at a hoisted real dir instead of the store and the bug can't occur.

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
# COLD store: keep it inside the repo (same filesystem as node_modules → hardlink import)
# via storeDir in pnpm-workspace.yaml, and wipe it before installing.
rm -rf .pnpm node_modules
pnpm install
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

On a **cold** store this is **deterministic**: *every* `0o644`-published bin is affected, on
every install. (A diagnostic build that stat'd the symlink targets showed all five candidates
at `targetMode=644`/`666` with `nlink=2` — i.e. the bin source is a hardlink to the non-exec
CAFS blob, and `fixBin`'s `chmod(0o755)` was never applied; if it had run the mode would be
`755` regardless of umask.) It only *looks* intermittent across CI runs because a warm store
cache carries a previously-fixed `0o755` forward.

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
the store bin source shares its inode with the CAFS `0o644` blob (`nlink=2`). For these bins
`fixBin`'s `chmod(0o755)` is **never applied**, so the bin is left at `0o644` — and executing
the `.bin` symlink yields `Permission denied` (exit 126).

The defining symptoms:

- **Only bins published without `+x` are ever affected** (confirmed by inspecting tarball
  modes: affected bins are `-rw-r--r--`, immune bins are `-rwxr-xr-x`).
- **Deterministic on a cold store** — *all* `0o644`-published bins, every install. A diagnostic
  build that stat'd the symlink targets reported `targetMode=644`/`666` (the umask default for
  a CAFS non-exec blob) with `nlink=2` for every candidate; a successful `fixBin` chmod would
  have produced `755` regardless of umask, proving the chmod never ran.
- **Warm store hides it.** Once the shared CAFS inode is flipped to `0o755` (by an earlier
  install's `fixBin` or workaround), the global store keeps it, so later runs see fewer/zero
  broken bins — which is what makes it *look* like a race across CI builds.
- **Linux only.** macOS/Windows import via reflink/copy (a fresh inode, copy-on-write), so the
  store bin never shares the `0o644` CAFS inode. Even forcing `package-import-method=hardlink`
  on macOS yields a fresh inode (`nlink=1`) and the chmod sticks, so it cannot reproduce there.

Likely-relevant code in `@pnpm/bins.linker` (`bins/linker/src/index.ts`): `linkBin` has a
fast-path at the top that returns **before** `ensureExecutable` when `node_modules/.bin/<name>`
already exists as a symlink pointing at `cmd.path` ("Skip if the existing bin already
references the correct target"). Under the global virtual store the `.bin` symlink is
materialized by store population before any `fixBin` pass, so every subsequent `linkBin`
early-returns and the `chmod(0o755)` on a `0o644`-published bin never runs. (The
`preferSymlinkedExecutables` branch that *would* chmod is never reached.)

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
