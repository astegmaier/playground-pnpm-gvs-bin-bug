# `enableGlobalVirtualStore: true` produces `node_modules/.bin/` shims without execute bit on Linux

Minimal reproduction of a pnpm bug we hit while enabling [`enableGlobalVirtualStore`](https://pnpm.io/global-virtual-store) on a large monorepo (Microsoft Loop's `office-bohemia`).

On **Linux**, `pnpm install` with `enableGlobalVirtualStore: true` writes the cmd-shim scripts in `node_modules/.bin/` with mode `644` instead of `755`. The very next attempt to invoke any of them dies with `sh: 1: <bin>: Permission denied` / `[ELIFECYCLE] Command failed with exit code 126`.

On **macOS** the same install produces mode `755` shims and runs cleanly. On **Linux** with `enableGlobalVirtualStore: false` (the pnpm default) the same install also produces mode `755` shims. Only the **Linux + GVS** combination drops the bit.

## Repo layout

```
package.json            # depends on cowsay@1.6.0; packageManager: pnpm@11.5.3
pnpm-workspace.yaml     # enableGlobalVirtualStore: true (only setting)
pnpm-lock.yaml          # checked in for reproducibility
repro.sh                # install + ls -la + run cowsay
ISSUE.md                # text suitable for pasting into a pnpm issue
```

## Run

```bash
./repro.sh
```

### On Linux (broken)

```text
==> pnpm install (enableGlobalVirtualStore: true, pnpm 11.5.3, Linux)

==> node_modules/.bin/ shim modes
-rw-r--r-- 1 user user 1310 … cowsay
-rw-r--r-- 1 user user 1310 … cowthink

==> Attempt to run cowsay via the shim that pnpm just produced
sh: 1: node_modules/.bin/cowsay: Permission denied

RESULT: shim failed with exit 126 — bug REPRODUCED.
```

### On macOS (works)

```text
==> pnpm install (enableGlobalVirtualStore: true, pnpm 11.5.3, Darwin)

==> node_modules/.bin/ shim modes
-rwxr-xr-x 1 andrew staff 1310 … cowsay
-rwxr-xr-x 1 andrew staff 1310 … cowthink

==> Attempt to run cowsay via the shim that pnpm just produced
 _______
< hello >
 -------
        \   ^__^
         \  (oo)\_______
            (__)\       )\/\
                ||----w |
                ||     ||

RESULT: shim ran successfully — bug NOT reproduced on this host.
```

## Why this matters

In a monorepo using `pnpm exec lage build` / `pnpm <script>` / direct `node_modules/.bin/<tool>` invocations from CI scripts, every entry point dies on the first call:

```text
$ lage test test:compat uploadTestCoverage --coverage --continue ...
sh: 1: lage: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

Every CI step that uses a bin shim fails. `pnpm install --force`, removing the `node_modules/.bin/<bin>` and re-installing, and switching to `--ignore-scripts` all reproduce the same mode-`644` shims.

## Workaround

Walk `node_modules/.bin/` after install and `chmod +x` anything missing the execute bit. On the affected monorepo this lives at the bottom of a workspace `postinstall` hook:

```js
function ensureBinShimsExecutable() {
  const binDir = path.join(process.cwd(), 'node_modules', '.bin');
  if (!fs.existsSync(binDir)) return;
  for (const entry of fs.readdirSync(binDir, { withFileTypes: true })) {
    const entryPath = path.join(binDir, entry.name);
    try {
      const stat = fs.statSync(entryPath);
      if ((stat.mode & 0o111) === 0) {
        fs.chmodSync(entryPath, stat.mode | 0o755);
      }
    } catch { /* skip broken symlinks */ }
  }
}
```

This is a no-op on macOS (and on Linux without GVS) because the bits are already set.

## What we know about the failure

- `node_modules/.bin/<bin>` is a regular cmd-shim shell script (`#!/bin/sh ... exec node …`), not a symlink. The script *content* is correct — the `# cmd-shim-target=…` marker on the last line resolves to a real file in the global virtual store under `~/.local/share/pnpm/store/v11/links/@/<pkg>/<ver>/<hash>/node_modules/<pkg>/…`.
- Only the file mode is wrong.
- `@zkochan/cmd-shim`'s [`chmodShim`](https://github.com/pnpm/cmd-shim/blob/main/src/index.ts) does `chmod(to, 0o755)` unconditionally after writing the shim, so either the chmod is silently failing under GVS+Linux, or pnpm is taking a different code path that creates the shim but skips `cmdShim` entirely. We have not isolated which.
- Pnpm's [warm-install fast path](https://github.com/pnpm/pnpm/blob/main/bins/linker/src/index.ts#L267-L280) `return`s early when an existing shim's `# cmd-shim-target=…` marker matches the source path. It does **not** check the executable bit. Once a shim ends up at mode 644, subsequent `pnpm install`s leave it that way — even `pnpm install --force` doesn't recover.

## Reset

```bash
rm -rf node_modules pnpm-lock.yaml
git checkout -- pnpm-lock.yaml
```

## Related context

This bug is one of a small set of regressions we hit while enabling `enableGlobalVirtualStore: true` on Microsoft Loop's `office-bohemia` monorepo (~600 workspaces, pnpm v11.5.3). The others (TypeScript module resolution failures, bundler `Module not found` errors for transitively-imported undeclared deps) are all consequences of the same underlying architectural change — symlinked packages whose realpaths now live outside the project tree — but the bin-shim one is a pure file-mode bug rather than a resolution bug, and it has nothing to do with the project's dependency graph.
