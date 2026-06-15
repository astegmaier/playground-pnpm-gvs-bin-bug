# `enableGlobalVirtualStore: true` produces `node_modules/.bin/` shims without execute bit on Linux *under concurrent install*

Attempt at a minimal reproduction of a pnpm bug we hit while enabling [`enableGlobalVirtualStore`](https://pnpm.io/global-virtual-store) on a large monorepo (Microsoft Loop's `office-bohemia`).

> **Status: does NOT reproduce as written.** This playground reliably runs to mode `755` on macOS, WSL + Ubuntu, and other Linux hosts. The bug fires on Microsoft Azure DevOps `ffx-1es-pool-centralus-{max,high}` Linux agents installing the ~5,420-package `office-bohemia` monorepo **only when the install completes within the normal ~22-27 s window**. On 2026-06-15 we triggered the same pipeline against a feed that was throttling (15-40 s response times per package; install took 6 m 10 s vs the usual ~25 s) and the bug **did not fire** — 0 entries needed restoration vs the previously-stable count of 5. The bug is a concurrent-IO race that needs scale + healthy network IO to surface.

On the affected build agent under normal network conditions, `pnpm install` with `enableGlobalVirtualStore: true` writes a **stable subset of 5 of the ~24** cmd-shim scripts in `node_modules/.bin/` with mode `644` instead of `755`. The very next attempt to invoke any of them dies with `sh: 1: <bin>: Permission denied` / `[ELIFECYCLE] Command failed with exit code 126`.

Original failing build: [ADO build 50082066](https://office.visualstudio.com/OC/_build/results?buildId=50082066), task `Build and Run Tests [test] with read-write cache`, log 49:

```
$ lage test test:compat uploadTestCoverage --coverage --continue --reporter adoLog ...
sh: 1: lage: Permission denied
[ELIFECYCLE] Command failed with exit code 126.
```

Workaround that does land: walk `node_modules/.bin/` after install and chmod 755 every entry missing the execute bit. The first build to run that workaround (50082391) reported `Restored executable bit on 5 node_modules/.bin entries`. See [Timing-vs-fire-rate table](#timing-vs-fire-rate) below — the count `5` was a *stable consequence* of the install reliably completing in ~25 s on a healthy ADO npm feed.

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

### What it would look like on the affected 1ES agent under a healthy feed

```text
==> node_modules/.bin/ shim modes
-rw-r--r-- 1 user user 1310 … cowsay
-rw-r--r-- 1 user user 1310 … cowthink

==> Attempt to run cowsay via the shim that pnpm just produced
sh: 1: node_modules/.bin/cowsay: Permission denied

RESULT: shim failed with exit 126 — bug REPRODUCED.
```

…but the 1-package playground has nowhere near enough packages to trigger the race under any conditions we've tested.

## Timing vs fire-rate

Verified from the ADO build logs (`scripts/pnpm-migration/logs/gvs/`):

| Build | pnpm install duration | pnpm | Bug fired? |
|---:|---:|:---:|:---:|
| 50082391 (2026-06-11) | ~25 s | 11.5.2 | ✅ 5 entries |
| 50082821 (2026-06-11) | ~27 s | 11.5.2 | ✅ 5 entries |
| 50083207 (2026-06-11) | ~26 s | 11.5.2 | ✅ 5 entries |
| 50083736 (2026-06-11) | ~26 s | 11.5.2 | ✅ 5 entries |
| 50218121 (2026-06-14) | ~22 s | 11.5.3 | ✅ 5 entries |
| 50218122 (2026-06-14) | ~22 s | 11.5.3 | ✅ 5 entries |
| **50250923 (2026-06-15)** | **6 m 10 s** ⚠️ | 11.5.3 | ❌ **0 entries** |

50250923 ran against an ADO npm feed that was throttling at 15-40 s per package (vs the normal sub-second response times). The install was ~14× slower than usual and the race did not fire — strong evidence the failure is a concurrency race in pnpm's bin-shim creation path that only manifests when many shims are written within a short time window.

## What we know

| Property | Affected (broken) | Local / WSL (works) |
|---|---|---|
| Host | ADO `ffx-1es-pool-centralus-max` & `ffx-1es-pool-centralus-high` Linux agents | macOS arm64, WSL Ubuntu |
| `enableGlobalVirtualStore` | `true` | `true` |
| pnpm version | `11.5.2` and `11.5.3` both reproduce | `11.5.2` & `11.5.3` both tested |
| Total bin entries in `node_modules/.bin/` | ~24 | 2 (cowsay+cowthink) |
| Workspaces | 304 projects, 5,420 packages | 0 projects, 1 package |
| Install duration when bug fires | ~22-27 s (healthy feed) | n/a |
| Install duration when bug doesn't fire | ~6 min (throttled feed) | <1 s |
| Store dir | `$(Build.SourcesDirectory)/.cache/pnpm/store` (same volume as `node_modules`) | default `~/.local/share/pnpm/store` |
| Working dir mount | `/mnt/azure_nvme_temp/_work/1/s` (NVMe scratch) | any |
| Shim type produced | cmd-shim shell scripts (`#!/bin/sh ...`), NOT symlinks | cmd-shim shell scripts |
| Bin shims with mode 644 after install | **5** under healthy feed, **0** under throttled feed | **0** |
| Known affected by name | `lage` (from `sh: 1: lage: Permission denied`) | n/a |
| Other 4 names | **unknown** — see [Next steps](#next-steps) | n/a |

## Hypotheses we have NOT ruled out

1. **Concurrent `writeFile` + `chmod` race in `@zkochan/cmd-shim`'s `writeShim`.** It does `unlink` → `writeFile (mode = 0o666 & ~umask)` → `chmod(0o755)`. If a *parallel* writer for a different shim somehow interleaves with this sequence (e.g., via graceful-fs's queue under EMFILE), the chmod could land on a different inode than the writeFile. Unlikely as written but not impossible.
2. **A second pnpm pass re-links the bin shims via a path that skips chmod.** Pnpm calls `linkBinsOfDependencies` after lifecycle scripts. The warm-install fast path in `linkBin` `return`s early if the existing shim's `# cmd-shim-target=…` marker matches the source path, without re-applying chmod. If the *first* pass left the shim at mode 644 (e.g., a graceful-fs queued chmod that errored out silently), the second pass would leave it that way.
3. **The 1ES `azure_nvme_temp` mount has a non-default umask or a filesystem quirk** that strips the exec bit on regular files written by certain syscalls under heavy concurrent IO. Hard to test without an agent.
4. **A pnpm lifecycle hook (postinstall script) for one of the 5 bins overwrites the shim** after pnpm's chmod. This would mean the 5 are exactly the bins owned by packages whose `postinstall` rewrites `node_modules/.bin/<self>`. Unlikely but cheap to rule out by naming the 5.

The fact that the race needs ~5,000 packages installing concurrently in ~25 s rules out *most* deterministic explanations — there has to be a concurrent-IO interaction somewhere.

## Next steps

1. **Wait for ADO feed to recover, retrigger PR build, confirm bug fires again with 5 entries** — to confirm the timing-race hypothesis is reproducible.
2. **Once the diagnostic build fires, read the names of the 5 from the postinstall log line.** The enhanced workaround in [`common/scripts/postinstall.js`](https://office.visualstudio.com/OC/_git/office-bohemia?path=/common/scripts/postinstall.js) on branch `ansteg/pnpm-gvs-test` now logs the names — that's exactly what the new draft PR #5340135 was set up for.
3. **Once we know the 5 by name**, look up each one's `package.json` `bin` field, check if it's a workspace package vs registry package, check whether the source binary is itself mode 644 in the npm tarball, and check for postinstall scripts that touch `node_modules/.bin/<self>`.
4. **Try to reproduce locally with a many-package install** using `pnpm install --child-concurrency=20 --network-concurrency=64` (or just normal defaults) against a synthetic 100-package workspace, on Linux. The race might be cheap enough to trigger on a single dev machine if we get the concurrency right.

If step 3 identifies a single package whose source `bin` file ships mode 644 in its npm tarball, we have a self-contained repro that should fire on any Linux host without a 5,000-package workspace.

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

No-op on macOS, WSL, on Linux without GVS, and on Linux with GVS but a throttled npm feed. Restores the missing exec bit on `ffx-1es-pool-centralus-*` agents under normal feed conditions.

## Reset

```bash
rm -rf node_modules pnpm-lock.yaml
git checkout -- pnpm-lock.yaml
```

## Related context

This is one of a small set of regressions surfaced while enabling `enableGlobalVirtualStore: true` on Microsoft Loop's `office-bohemia` monorepo (pnpm 11.5.2/11.5.3). The others (TypeScript module resolution failures, bundler `Module not found` errors for transitively-imported undeclared deps) are consequences of the same underlying architectural change — symlinked packages whose realpaths now live outside the project tree — but the bin-shim one is a pure file-mode bug that needs scale to surface, and it has nothing to do with the project's dependency graph.
