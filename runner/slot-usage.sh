#!/usr/bin/env bash
# Prints one JSON line with what a finished job left in each of its disposable places and what its unit
# wrote to disk (called by gh-runner-slot before it deletes the slot).
#   gh-runner-slot-usage <unit> <slot dir> <work dir>
# "used" is allocated bytes per place. "written" is bytes per block device (major:minor) from the unit's
# io.stat, and null outside the unit (a leftover that `reap` removes). A value that cannot be read in
# time is null. Only sizes are printed: file names, also those in du's error messages, stay out of the log.
set -euo pipefail
UNIT="$1"; S="$2"; WORK="$3"
CGROUP_ROOT="${SLOT_USAGE_CGROUP_ROOT:-/sys/fs/cgroup}"
PROC_CGROUP="${SLOT_USAGE_PROC_CGROUP:-/proc/self/cgroup}"

# du does not follow symlinks below its argument, and the arguments are directories only host root can
# replace. The limit keeps a huge tree from holding the job's CPUs and memory reservation: at most 20 s in all.
used() {
  local out
  if out="$(timeout -k 1 5 du -s -B1 -- "$1" 2>/dev/null)" && [[ "$out" =~ ^([0-9]+)[[:space:]] ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf null
  fi
}

# ExecStopPost runs in a child cgroup (.control) of the delegated unit; the unit's own io.stat also
# counts the job's cgroups that are already gone.
written() {
  local line path="" dev rest sep="" out=""
  while IFS= read -r line; do
    case "$line" in 0::*/"$UNIT.service"|0::*/"$UNIT.service"/*) path="${line#0::}" ;; esac
  done < "$PROC_CGROUP"
  path="$CGROUP_ROOT${path%%/"$UNIT.service"*}/$UNIT.service/io.stat"
  [ -r "$path" ] || { printf null; return; }
  while read -r dev rest; do
    if [[ "$dev" =~ ^[0-9]+:[0-9]+$ && " $rest " =~ \ wbytes=([0-9]+)\  ]]; then
      out+="$sep\"$dev\":${BASH_REMATCH[1]}"; sep=,
    fi
  done < "$path"
  printf '{%s}' "$out"
}

printf '{"event":"slot_usage","unit":"%s","used":{"rootfs":%s,"work":%s,"tmp":%s,"docker":%s},"written":%s}\n' \
  "$UNIT" "$(used "$S/upper")" "$(used "$WORK")" "$(used "$S/tmp")" "$(used "$S/docker")" "$(written)"
