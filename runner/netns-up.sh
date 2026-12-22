#!/usr/bin/env bash
# Host side of the job networks (idempotent). Each job's veth pair is made by gh-runner-jobnet.
#  - NAT for traffic leaving <prefix>.0.0/16
#  - a dummy interface gh-svc holding the service address, where the Docker Hub mirror listens
#  - jobs reach nothing on the host or on private networks except that mirror
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
NET="$JOB_NET_PREFIX.0.0/16"
sysctl -qw net.ipv4.ip_forward=1
ip link show gh-svc >/dev/null 2>&1 || ip link add gh-svc type dummy
ip addr replace "$SERVICE_ADDR/32" dev gh-svc
ip link set gh-svc up
iptables -t nat -C POSTROUTING -s "$NET" ! -d "$NET" -j MASQUERADE 2>/dev/null \
  || iptables -t nat -A POSTROUTING -s "$NET" ! -d "$NET" -j MASQUERADE
# Keep job traffic flowing even if the host dockerd sets the FORWARD policy to DROP.
for dir in -i -o; do
  iptables -C FORWARD "$dir" gv+ -j ACCEPT 2>/dev/null || iptables -I FORWARD "$dir" gv+ -j ACCEPT
done
iptables -N GH-JOB-IN 2>/dev/null || iptables -F GH-JOB-IN
iptables -A GH-JOB-IN -d "$SERVICE_ADDR" -p tcp --dport "$MIRROR_PORT" -j ACCEPT
iptables -A GH-JOB-IN -j REJECT
iptables -N GH-JOB-OUT 2>/dev/null || iptables -F GH-JOB-OUT
# The host dockerd DNATs the mirror port to docker0, so that traffic passes FORWARD.
iptables -A GH-JOB-OUT -m conntrack --ctstate DNAT --ctorigdst "$SERVICE_ADDR" -p tcp --dport "$MIRROR_PORT" -j RETURN
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
  iptables -A GH-JOB-OUT -d "$net" -j REJECT
done
# Evaluate these chains first, before the NixOS firewall and the ACCEPT rules above.
while iptables -D INPUT -i gv+ -j GH-JOB-IN 2>/dev/null; do :; done
iptables -I INPUT 1 -i gv+ -j GH-JOB-IN
while iptables -D FORWARD -i gv+ -j GH-JOB-OUT 2>/dev/null; do :; done
iptables -I FORWARD 1 -i gv+ -j GH-JOB-OUT
echo "job network ready"
