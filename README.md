# `enableGlobalVirtualStore: true` produces `node_modules/.bin/` shims without execute bit on Linux *at scale*

Attempt at a minimal reproduction of a pnpm bug we hit while enabling [`enableGlobalVirtualStore`](https://pnpm.io/global-virtual-store) on a large monorepo (Microsoft Loop's `office-bohemia`).

> **Status: does NOT reproduce as written.** This playground reliably runs to mode `755` on macOS, WSL + Ubuntu, and other Linux hosts. The bug only manifests on Microsoft Azure DevOps `ffx-1es-pool-centralus-max` / `ffx-1es-pool-centralus-high` Linux agents *combined with* a fresh, cold install of the ~5,420-package `office-bohemia` monorepo. See [What we know](#what-we-know) for the empirical pattern and [Next steps](#next-steps) for what would actually pin this down. The `package.json` / `pnpm-workspace.yaml` here are kept as the smallest possible *shape* of the trigger (single dep + GVS) even though they don't fire the bug.

On the affected build agent, `pnpm install` with `enableGlobalVirtualStore: true` writes a **deterministic, count-stable subset of 5 of the ~24** cmd-shim scripts in `node_modules/.bin/` with mode `644` instead of `755`. The very next attempt to invoke any of them dies with `sh: 1: <bin>: Permission denied` / `[ELIFECYCLE] Command failed with exit code 126`.

Original failing build: [ADO build 50082066](https://office.visualstudio.com/OC/_build/results?buildId=50082066), task `Build and Run Tests [test] with read-write cache`, log 49:

```
$ lage test test:compat uploadTestCoverage --coverage --continue --reporter adoLog ...
sh: 1: lage: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

Workaround that does land: walk `node_modules/.bin/` after install and chmod 755 every entry missing the execute bit. The first build to run that workaround (50082391) reported `Restored executable bit on 5 node_modules/.bin entries`. **Every subsequent build, on either agent pool, restored exactly 5 entries** — see [`scripts/pnpm-migration/logs/gvs/post-master-merge-rebase-2026-06-10.md`](https://office.visualstudio.com/OC/_git/office-bohemia?path=/scripts/pnpm-migration/logs/gvs/post-master-merge-rebase-2026-06-10.md) for the timeline. The count's stability suggests a deterministic property of those 5 specific bins, not a race.

## Repo layout

```
package.json            # depends on cowsay@1.6.0; packageManager: pnpm@11.5.2
pnpm-workspace.yaml     # enableGlobalVirtualStore: true (only setting)
pnpm-lock.yaml          # checked in for reproducibility
repro.sh                # install + ls -la + run cowsay
ISSUE.md                # text suitable for pasting into a pnpm issue
```

## Run

```bash
./repro.sh
```

### Expected (on every host tested so far — bug NOT triggered)

```text
==> pnpm install (enableGlobalVirtualStore: true, pnpm 11.5.2, Linux|Darwin)

==> node_modules/.bin/ shim modes
-rwxr-xr-x 1 user user 1310 … cowsay
-rwxr-xr-x 1 user user 1310 … cowthink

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

### What it would look like on the affected 1ES agent (extrapolated from the office-bohemia failure)

```text
==> node_modules/.bin/ shim modes
-rw-r--r-- 1 user user 1310 … cowsay
-rw-r--r-- 1 user user 1310 … cowthink

==> Attempt to run cowsay via the shim that pnpm just produced
sh: 1: node_modules/.bin/cowsay: Permission denied

RESULT: shim failed with exit 126 — bug REPRODUCED.
```

…but no host outside the 1ES + office-bohemia combination has produced that output yet.

## What we know

Verified from the ADO build logs ([50082066](https://office.visualstudio.com/OC/_build/results?buildId=50082066) failed, [50082391](https://office.visualstudio.com/OC/_build/results?buildId=50082391) and later succeeded with the workaround):

| Property | Affected (broken) | Local / WSL (works) |
|---|---|---|
| Host | ADO `ffx-1es-pool-centralus-max` & `ffx-1es-pool-centralus-high` Linux agents | macOS arm64, WSL Ubuntu |
| `enableGlobalVirtualStore` | `true` | `true` |
| pnpm version | `11.5.2` (installed via `npm install --prefix $(Agent.TempDirectory)/pnpm-global pnpm@11.5.2`) | `11.5.2` & `11.5.3` both tested |
| Total bin entries in `node_modules/.bin/` | ~24 | 2 (cowsay+cowthink) |
| Workspaces | 304 projects, 5,420 packages | 0 projects, 1 package |
| Install style | cold (`reused 0, downloaded 4977, added 5420` in 24s) | cold, but trivial |
| Store dir | `$(Build.SourcesDirectory)/.cache/pnpm/store` (same volume as `node_modules`) | default `~/.local/share/pnpm/store` |
| Working dir mount | `/mnt/azure_nvme_temp/_work/1/s` (NVMe scratch) | any |
| Shim type produced | cmd-shim shell scripts (`#!/bin/sh ...`), NOT symlinks | cmd-shim shell scripts |
| Bin shims with mode 644 after install | **exactly 5, every build, every job** | **0** |
| Known affected by name | `lage` (from `sh: 1: lage: Permission denied`) | n/a |
| Other 4 names | **unknown** — workaround only logs the count | n/a |

The count being a stable `5` across 4+ builds and 6+ jobs on two different 1ES pools is the strongest clue we have. It's not a flake; the same 5 entries (or 5 entries chosen by the same deterministic property) misbehave every time.

## Hypotheses we have NOT ruled out

1. **One of the 5 binaries' source file is mode 644 in the npm tarball, and pnpm relies on it being mode 755.** Pnpm's [`linkBin`](https://github.com/pnpm/pnpm/blob/v11.5.3/bins/linker/src/index.ts) calls `fixBin(cmd.path, 0o755)` on the *source* binary as a sibling of the cmd-shim write. The shim itself gets chmod 755 via [`@zkochan/cmd-shim`'s `chmodShim`](https://github.com/pnpm/cmd-shim/blob/main/src/index.ts). If something is dropping the shim's mode between the chmod and our postinstall walk, that's the bug.
2. **A workspace-package bin re-link races a registry-package bin re-link** in the second `linkBinsOfDependencies` pass and the shim ends up with the post-`writeFile` default mode (`0o666 & ~umask` → `0o644`). Office-bohemia has 304 workspaces with 5,420 packages; the playground has neither.
3. **The 1ES `azure_nvme_temp` mount has a non-default umask or a filesystem flag** that strips the suid/exec bits on regular files written by certain syscalls under heavy concurrent IO. The store-dir override puts the pnpm cache on the same mount, so cross-mount chmod isn't the trigger.
4. **A pnpm lifecycle hook (postinstall script) for one of the 5 bins overwrites the shim** after pnpm's chmod. This would mean the 5 are exactly the bins owned by packages whose `postinstall` rewrites `node_modules/.bin/<self>`. Unlikely (rare antipattern) but cheap to rule out by naming the 5.

## Next steps

The smallest unblocking experiment: **make the workaround log the names of the 5 affected entries** on the next PR build. Patch in [`common/scripts/postinstall.js`](https://office.visualstudio.com/OC/_git/office-bohemia?path=/common/scripts/postinstall.js):

```diff
-      if ((stat.mode & 0o111) === 0) {
+      const wasBad = (stat.mode & 0o111) === 0;
+      if (wasBad) {
         fs.chmodSync(entryPath, stat.mode | 0o755);
         fixedCount++;
+        fixedNames.push(entry.name);
       }
 ...
-  if (fixedCount > 0) {
-    console.log(`[bin-shims] Restored executable bit on ${fixedCount} node_modules/.bin entries (pnpm GVS workaround).`);
+  if (fixedCount > 0) {
+    console.log(`[bin-shims] Restored executable bit on ${fixedCount} node_modules/.bin entries: ${fixedNames.join(', ')} (pnpm GVS workaround).`);
   }
```

Once we know the 5 by name, we can:
- look up each one's `package.json` `bin` field to see if it's a workspace package, a registry package, has `engines.runtime`, has a postinstall script;
- check whether the *source* files those 5 shims point to are mode 644 in their respective npm tarballs (`tar tvfz` against the published tarball);
- bisect by installing only those 5 + their direct/peer deps in this playground, against the actual 1ES agent.

If after step 2 we have a single npm tarball whose source `bin` file ships at mode 644, we have a self-contained repro that should fire on any Linux host, not just 1ES.

## Workaround (in production today)

In [`common/scripts/postinstall.js`](https://office.visualstudio.com/OC/_git/office-bohemia?path=/common/scripts/postinstall.js):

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

No-op on macOS, WSL, and on Linux without GVS. Restores the missing exec bit on `ffx-1es-pool-centralus-*` agents.

## Reset

```bash
rm -rf node_modules pnpm-lock.yaml
git checkout -- pnpm-lock.yaml
```

## Related context

This is one of a small set of regressions surfaced while enabling `enableGlobalVirtualStore: true` on Microsoft Loop's `office-bohemia` monorepo (pnpm 11.5.2). The others (TypeScript module resolution failures, bundler `Module not found` errors for transitively-imported undeclared deps) are consequences of the same underlying architectural change — symlinked packages whose realpaths now live outside the project tree — but the bin-shim one is a pure file-mode bug rather than a resolution bug, and it has nothing to do with the project's dependency graph.
