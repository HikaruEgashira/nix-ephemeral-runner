#!/usr/bin/env bash
# Builds the base rootfs when what goes into it changed, or always with --force (the weekly rebuild).
#   gh-runner-build-base [--force]
# BASE_INPUTS is a digest Nix computes from the build scripts, the in-job files and the tool versions;
# a version whose recorded digest matches is kept, so host-only changes never rebuild the base.
# Jobs keep using the current base meanwhile; a new one becomes current only after the acceptance test.
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
exec 9>"$ROOT/base.lock"
flock -n 9 || { echo "another base build is running"; exit 0; }
force=0
if [ "${1:-}" = --force ]; then force=1; fi
current=""
if [ -e "$ROOT/base-cli" ]; then current="$(cat "$(readlink -f "$ROOT/base-cli").inputs" 2>/dev/null || true)"; fi
if [ "$force" = 1 ] || [ "$current" != "${BASE_INPUTS:-}" ]; then
  out="$(mktemp)"
  trap 'rm -f "$out"' EXIT
  BASE_CLI_OUT="$out" gh-runner-build-base-cli
  new="$(cat "$out")"
  if ! gh-runner-accept "$new"; then
    rm -rf -- "$new" "$new.inputs"
    echo "the new base failed the acceptance test; kept the current one" >&2
    exit 1
  fi
  gh-runner-promote-base "$new"
else
  echo "base-cli is current ($current)"
fi
if [ "${GUI_SLOTS:-0}" -gt 0 ]; then
  # The GUI layer is a diff against one base-cli version; rebuild it when the base changed.
  old="$(readlink -f "$ROOT/base-gui" 2>/dev/null || true)"
  if [ ! -e "$ROOT/base-gui" ] || [ "$(cat "$old.lower" 2>/dev/null)" != "$(readlink -f "$ROOT/base-cli")" ]; then
    gh-runner-build-base-gui
    if ! gh-runner-accept --gui; then
      new="$(readlink -f "$ROOT/base-gui")"
      if [ -d "$old" ] && [ "$old" != "$new" ]; then
        ln -sfn "$old" "$ROOT/base-gui.tmp"
        mv -T "$ROOT/base-gui.tmp" "$ROOT/base-gui"
      else
        rm -f "$ROOT/base-gui"
      fi
      rm -rf -- "$new" "$new.lower"
      echo "the new GUI base failed the acceptance test; kept the previous one" >&2
      exit 1
    fi
  fi
fi
# Remove versions no slot uses any more.
for d in "$ROOT"/base-cli.* "$ROOT"/base-gui.*; do
  case "$d" in *.inputs|*.lower|*.tmp) continue ;; esac
  [ -d "$d" ] || continue
  [ "$d" = "$(readlink -f "$ROOT/base-cli")" ] && continue
  [ -e "$ROOT/base-gui" ] && [ "$d" = "$(readlink -f "$ROOT/base-gui")" ] && continue
  if [ -e "$ROOT/base-gui" ] && [ "$d" = "$(cat "$(readlink -f "$ROOT/base-gui").lower" 2>/dev/null)" ]; then continue; fi
  grep -qsF "$d" /proc/mounts && continue
  rm -rf -- "$d" "$d.inputs" "$d.lower"
done
