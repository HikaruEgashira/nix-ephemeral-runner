#!/usr/bin/env bash
# Creates or removes the veth pair of one job.
#   gh-runner-jobnet up <id>     host side gv<id> (with an address) and gc<id> for the job;
#                                prints "JOB_IP/30 HOST_IP" for the job side
#   gh-runner-jobnet down <id>
# The network namespace is not created here: it must belong to the job's user namespace so that the
# job's own dockerd can configure bridges and iptables. systemd-nspawn --private-network creates it,
# gh-runner-slot moves gc<id> into it, and the job's entry point configures the address.
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
CMD="$1"; ID="$2"
DIR=/run/gh-runner/net; mkdir -p "$DIR"

case "$CMD" in
up)
  # Claim a free index atomically; <prefix>.0.0/30 stays reserved for the host.
  start=$((16#${ID: -4} % 4000))
  for ((offset=0; offset<4000; offset++)); do
    i=$(((start + offset) % 4000 + 1))
    ln -sT "$ID" "$DIR/$i" 2>/dev/null && break
  done
  ((offset < 4000)) || { echo "no free job network" >&2; exit 1; }
  a=$((i / 64)); b=$(( (i % 64) * 4 ))
  HOST_IP="$JOB_NET_PREFIX.$a.$((b + 1))"; JOB_IP="$JOB_NET_PREFIX.$a.$((b + 2))"
  ip link add "gv$ID" type veth peer name "gc$ID"
  ip addr add "$HOST_IP/30" dev "gv$ID"; ip link set "gv$ID" up
  echo "$JOB_IP/30 $HOST_IP"
  ;;
down)
  if ! ip link del "gv$ID" 2>/dev/null; then
    links="$(ip -o link show)" || exit 1
    if grep -Eq "^[0-9]+: gv${ID}(@|:)" <<< "$links"; then
      echo "network still active for $ID; retaining lease" >&2
      exit 1
    fi
  fi
  for d in "$DIR"/*; do
    if [ -L "$d" ] && [ "$(readlink "$d")" = "$ID" ]; then rm -f "$d"; fi
  done
  ;;
*)
  echo "usage: gh-runner-jobnet up|down <id>" >&2; exit 2 ;;
esac
