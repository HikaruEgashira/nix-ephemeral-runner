#!/usr/bin/env bash
# Builds the base rootfs when what goes into it changed, or always with --force (the weekly rebuild).
#   gh-runner-build-base [--force]
# BASE_INPUTS is a digest Nix computes from the build scripts, the in-job files and the tool versions;
# a version whose recorded digest matches is kept, so host-only changes never rebuild the base.
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/gh-runner/runner.conf}"
force=0
if [ "${1:-}" = --force ]; then force=1; fi
current=""
if [ -e "$ROOT/base-cli" ]; then current="$(cat "$(readlink -f "$ROOT/base-cli").inputs" 2>/dev/null || true)"; fi
if [ "$force" = 1 ] || [ "$current" != "${BASE_INPUTS:-}" ]; then
  gh-runner-build-base-cli
else
  echo "base-cli is current ($current)"
  gh-runner-promote-base "$(readlink -f "$ROOT/base-cli")"
fi
if [ "${GUI_SLOTS:-0}" -gt 0 ]; then
  # The GUI layer is a diff against one base-cli version; rebuild it when the base changed.
  if [ ! -e "$ROOT/base-gui" ] || [ "$(cat "$(readlink -f "$ROOT/base-gui").lower" 2>/dev/null)" != "$(readlink -f "$ROOT/base-cli")" ]; then
    gh-runner-build-base-gui
  fi
fi
# Remove versions no slot uses any more.
for d in "$ROOT"/base-cli.* "$ROOT"/base-gui.*; do
  case "$d" in *.inputs|*.lower) continue ;; esac
  [ -d "$d" ] || continue
  [ "$d" = "$(readlink -f "$ROOT/base-cli")" ] && continue
  [ -e "$ROOT/base-gui" ] && [ "$d" = "$(readlink -f "$ROOT/base-gui")" ] && continue
  if [ -e "$ROOT/base-gui" ] && [ "$d" = "$(cat "$(readlink -f "$ROOT/base-gui").lower" 2>/dev/null)" ]; then continue; fi
  grep -qsF "$d" /proc/mounts && continue
  rm -rf -- "$d" "$d.inputs" "$d.lower"
done
