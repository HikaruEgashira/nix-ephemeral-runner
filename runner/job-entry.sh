#!/usr/bin/env bash
# Entry point of a job, run as root in the job (an unprivileged uid on the host):
#  1. configures the veth gh-runner-slot moved into the job's network namespace
#  2. starts the job's own dockerd (data under /var/lib/docker, a disposable host directory)
#  3. reads and deletes /etc/gh-job.env (the JIT config), then runs the command as `runner`
#   job-entry.sh <command...>
if [ -n "${GH_JOB_IF:-}" ]; then
  for _ in $(seq 200); do ip link show "$GH_JOB_IF" >/dev/null 2>&1 && break; sleep 0.05; done
  ip link set lo up
  ip link set "$GH_JOB_IF" name eth0
  ip addr add "$GH_JOB_ADDR" dev eth0
  ip link set eth0 up
  ip route add default via "$GH_JOB_GW"
  unset GH_JOB_IF GH_JOB_ADDR GH_JOB_GW
fi
dockerd >/var/log/dockerd.log 2>&1 &
for _ in $(seq 100); do
  [ -S /var/run/docker.sock ] && docker info >/dev/null 2>&1 && break
  sleep 0.1
done
docker info >/dev/null 2>&1 || { echo "dockerd failed to start:"; tail -20 /var/log/dockerd.log; }
if [ -f /etc/gh-job.env ]; then
  while IFS= read -r line; do k="${line%%=*}"; [ -n "$k" ] && [ "$k" != "$line" ] && export "$k=${line#*=}"; done < /etc/gh-job.env
  rm -f /etc/gh-job.env
fi
export ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/bin/cache-select.sh
exec setpriv --reuid=runner --regid=runner --init-groups \
  env HOME=/home/runner USER=runner LOGNAME=runner "$@"
