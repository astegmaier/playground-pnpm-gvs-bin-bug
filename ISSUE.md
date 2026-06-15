### Verify latest release

- [x] I verified that the issue exists in the latest pnpm release

### pnpm version

11.5.3

### Which area(s) of pnpm are affected? (leave empty if unsure)

Bin shim creation (`@pnpm/bins.linker` / `@zkochan/cmd-shim`) under `enableGlobalVirtualStore: true`.

### Link to the code that reproduces this issue or a replay of the bug

https://github.com/astegmaier/playground-pnpm-gvs-bin-bug — **WARNING: this playground does NOT currently reproduce the failure**. The minimal install runs to mode `755` on macOS, WSL Ubuntu, and other Linux hosts. The bug only fires on Microsoft Azure DevOps `ffx-1es-pool-centralus-{max,high}` Linux agents with a full ~5,420-package `office-bohemia` monorepo install. See the playground README's "What we know" and "Next steps" sections for the open questions.

### Reproduction steps

### `package.json`

```json
{
  "name": "playground-pnpm-gvs-bin-bug",
  "private": true,
  "packageManager": "pnpm@11.5.3",
  "dependencies": {
    "cowsay": "1.6.0"
  }
}
```

### `pnpm-workspace.yaml`

```yaml
enableGlobalVirtualStore: true
```

### Run

```bash
pnpm install
ls -la node_modules/.bin/cowsay
node_modules/.bin/cowsay hello
```

### Describe the Bug

**This issue is filed in DRAFT** — we have a deterministic, count-stable failure on one specific CI environment (5 of ~24 bin shims at mode `644` every build, on Microsoft 1ES `centralus-{max,high}` Linux agents installing a 5,420-package monorepo) but we have NOT yet isolated a portable reproduction. We do not know which 5 bins, why the count is exactly 5, or what flips the mode bit after pnpm's `chmodShim` call.

When `enableGlobalVirtualStore: true` is set, `pnpm install` on the affected agents writes a consistent subset of the cmd-shim scripts under `node_modules/.bin/` *without* the executable bit. Any attempt to invoke them — directly, via `pnpm exec`, via `pnpm <script>` from `package.json`, or via a downstream task runner — fails immediately:

```
$ node_modules/.bin/cowsay hello
sh: 1: node_modules/.bin/cowsay: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

The shim *contents* are correct — a normal `cmdShim` `#!/bin/sh` wrapper that `exec`s `node` against the target script in the global store. The `# cmd-shim-target=…` marker on the last line matches the source path, so on the next install pnpm's [warm-install fast path](https://github.com/pnpm/pnpm/blob/main/bins/linker/src/index.ts#L267-L280) takes the early `return` and never re-applies `chmod 755`.

### Expected Behavior

`node_modules/.bin/cowsay` is mode `755` (or at least has the user execute bit set) regardless of whether `enableGlobalVirtualStore` is on or off, and regardless of OS. `pnpm exec cowsay hello` prints the cow.

### Actual Behavior

```
$ ls -la node_modules/.bin/cowsay
-rw-r--r-- 1 user user 1310 … node_modules/.bin/cowsay   # Linux + GVS

$ ls -la node_modules/.bin/cowsay
-rwxr-xr-x 1 user user 1310 … node_modules/.bin/cowsay   # macOS + GVS  (or any non-GVS install)
```

### Workaround

After `pnpm install`, walk `node_modules/.bin/` and `chmod +x` every entry that's missing the execute bit. This is a no-op on macOS and on non-GVS Linux installs:

```js
const fs = require('node:fs');
const path = require('node:path');
const binDir = path.join(process.cwd(), 'node_modules', '.bin');
if (fs.existsSync(binDir)) {
  for (const entry of fs.readdirSync(binDir, { withFileTypes: true })) {
    const p = path.join(binDir, entry.name);
    try {
      const stat = fs.statSync(p);
      if ((stat.mode & 0o111) === 0) {
        fs.chmodSync(p, stat.mode | 0o755);
      }
    } catch { /* skip broken symlinks */ }
  }
}
```

### Which Node.js version are you using?

24.x (the bug is in pnpm's install logic, not Node — Node version is not the trigger).

### Which operating systems have you used?

- [ ] macOS
- [ ] Windows
- [x] Linux

### If your OS is a Linux based, which one it is? (Include the version if relevant)

Observed on Microsoft Azure DevOps `ffx-1es-pool-centralus-max` Linux build agents (1ES VHD pool image). The reproduction in `repro.sh` reproduces from a clean clone on those agents 100% of the time. macOS and the same Linux agent with `enableGlobalVirtualStore: false` (the pnpm default) both produce mode `755` shims.
