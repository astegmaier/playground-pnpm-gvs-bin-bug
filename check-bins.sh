#!/usr/bin/env bash
# Reports, for every node_modules/.bin/<name>, whether the entry is runnable.
# The bug makes a .bin entry a symlink whose TARGET (the bin source in the global
# virtual store) lacks the executable bit. `ls -l node_modules/.bin` looks fine
# because a symlink's own mode is always lrwxrwxrwx — you must stat the TARGET.
set -u
bindir="node_modules/.bin"
[ -d "$bindir" ] || { echo "no $bindir (run pnpm install first)"; exit 2; }

bad=0
for entry in "$bindir"/*; do
  name="$(basename "$entry")"
  if [ -L "$entry" ]; then
    # Resolve the symlink target and read the TARGET's mode (stat follows links).
    if target="$(readlink -f "$entry" 2>/dev/null)" && [ -n "$target" ] && [ -e "$target" ]; then
      mode="$(stat -c '%a' "$target" 2>/dev/null || stat -f '%Lp' "$target" 2>/dev/null)"
      kind="symlink -> $target"
    else
      mode="???"; kind="broken symlink"
    fi
  else
    mode="$(stat -c '%a' "$entry" 2>/dev/null || stat -f '%Lp' "$entry" 2>/dev/null)"
    kind="regular file (cmd-shim)"
  fi
  # Executable if any of the owner/group/other x bits are set.
  if [ -x "$entry" ]; then
    : # runnable
  else
    echo "NOT EXECUTABLE: $name (target mode=$mode) [$kind]"
    bad=$((bad + 1))
  fi
done

if [ "$bad" -eq 0 ]; then
  echo "OK: all $bindir entries are executable"
  exit 0
fi
echo "FAIL: $bad bin(s) not executable — bug reproduced"
exit 1
