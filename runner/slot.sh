#!/usr/bin/env bash
# Builds one disposable job environment, runs the JIT runner in it and destroys it.
# The dispatcher starts it with systemd-run (CPU and memory limits and cgroup delegation are on that unit):
#   gh-runner-slot <cli|gui> <unit>
#   gh-runner-slot cleanup <unit>    (ExecStopPost)
#   gh-runner-slot reap              (removes leftovers of units that are gone)
#
# Each job is VM-like: its own network namespace and its own dockerd. It shares only the read-only root
# from the Nix store, /nix (through the daemon), the shared cache partition and the host side of its work folder.
#
# A job is not host root. --private-users=pick gives each job its own 65536-uid range, so root in the job
# (sudo included) is an unprivileged uid on the host. Capabilities apply only inside the job's user
# namespace: dockerd, mount and iptables work on the job's own namespaces, never on host files,
# processes or sysctls.
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
JOB_FILES="${GH_RUNNER_JOB_FILES:?set by the package}"
FAST_ENTRY="${GH_RUNNER_FAST_ENTRY:?set by the package}"
export SYSTEMD_NSPAWN_UNIFIED_HIERARCHY=1   # the host is cgroup v2 only
export SYSTEMD_SECCOMP=0                    # do not block the syscalls dockerd and runc use
if [ "$1" = reap ]; then
  for claim in "$ROOT"/slots/.owner-*; do
    [ -L "$claim" ] || continue
    unit="$(readlink "$claim")"
    state="$(systemctl show -p ActiveState -p Job -p LoadState "$unit" 2>/dev/null)" || {
      grep -qx 'LoadState=not-found' <<< "$state" || continue
    }
    if grep -Eq '^Job=.+$' <<< "$state" && ! grep -qx 'Job=0' <<< "$state"; then continue; fi
    if grep -Eq '^(ActiveState=(inactive|failed)|LoadState=not-found)$' <<< "$state"; then
      "$0" cleanup "$unit"
    fi
  done
  exit 0
fi
KIND="$1"; UNIT="$2"; ID="${UNIT##*-}"
[[ "$UNIT" =~ ^${UNIT_PREFIX}-(cli|gui|agent)-[0-9]+c-([0-9a-f]{4}|sync)[0-9a-f]{4}$ ]] || exit 1
S="$ROOT/slots/$UNIT"
CLAIM="$ROOT/slots/.owner-$ID"
WORK="/w/$ID"                          # short path: Unix sockets are limited to 107 bytes
ENV_FILE="/run/gh-runner/$UNIT.env"    # JIT config, written 0600 by the dispatcher

cleanup() {
  rm -f "$ENV_FILE"
  [ "$(readlink "$CLAIM" 2>/dev/null)" = "$UNIT" ] || return 0
  if mountpoint -q "$S/root"; then umount -l "$S/root"; fi
  if mountpoint -q "$S/sysfs"; then umount -l "$S/sysfs"; fi
  gh-runner-jobnet down "$ID" || return 1
  # What the job wrote and where, for the journal. Losing the record must not keep the slot.
  gh-runner-slot-usage "$UNIT" "$S" "$WORK" || true
  rm -rf -- "$S"
  gh-runner-worktree destroy "$ID" >/dev/null
  rm -f "$CLAIM"
}
if [ "$KIND" = cleanup ]; then cleanup; exit 0; fi

case "$KIND" in
  cli) LOWER="$JOB_ROOT"; ENTRY=("$JOB_FILES/job-entry.sh" /opt/actions-runner/run.sh) ;;
  gui) LOWER="$JOB_ROOT_GUI"; ENTRY=("$JOB_FILES/job-entry.sh" "$JOB_FILES/gui-entry.sh") ;;
  *) echo "unknown kind: $KIND" >&2; exit 1 ;;
esac

# Acceptance test: run SLOT_TEST_SCRIPT instead of the runner (nothing is registered with GitHub).
if [ -n "${SLOT_TEST_SCRIPT:-}" ]; then
  ENTRY=("$JOB_FILES/job-entry.sh" /bin/bash /tmp/slot-test.sh)
fi
mkdir -p "$ROOT/slots"
[[ ! -e "$WORK" && ! -L "$WORK" && ! -e "$S" ]] || exit 1
ln -sT "$UNIT" "$CLAIM"
# shellcheck disable=SC2329  # invoked by the EXIT trap
stop_helpers() {
  if [ -n "${NP:-}" ]; then kill "$NP" 2>/dev/null || true; fi
  if [ -n "${VNC:-}" ]; then kill "$VNC" 2>/dev/null || true; fi
  if [ "${GH_RUNNER_POST_STOP:-}" != 1 ]; then cleanup; fi
}
trap stop_helpers EXIT
trap 'exit 143' TERM INT
mkdir -m 700 "$S"
mkdir -p "$S/upper/etc" "$S/upper/usr/bin" "$S/upper/home/runner/"{.cache,.cargo/registry} \
  "$S/upper/opt/"{actions-runner,rustup/toolchains} "$S/work" "$S/root" "$S/tmp" "$S/docker" "$S/sysfs" "$S/sel"
WORK_MODE="$(gh-runner-worktree create "$ID")"
chmod 1777 "$S/tmp"
chown 1001:1001 "$WORK"
chown -R 1001:1001 "$S/upper/home/runner" "$S/upper/opt/"{actions-runner,rustup}
install -m 644 -o 1001 -g 1001 "$LOWER/opt/rustup/settings.toml" "$S/upper/opt/rustup/settings.toml"
install -d -m 1777 "$S/upper/var/tmp"
# The store cannot hold setuid files. $S is closed to other host users (below).
install -m 4755 "$SUDO" "$S/upper/usr/bin/sudo"
chmod 700 "$S/sel"
# Setuid files a job leaves must not be reachable by unprivileged host processes: close $S and $WORK.
chmod 700 "$S" "$WORK"
# Cache owner: the owner of the repository the runner was registered for. A JIT runner only takes jobs
# of that repository, so a job cannot claim another owner's cache.
OWNER="${GH_JOB_OWNER:-}"
if [ -n "${SLOT_TEST_SCRIPT:-}" ]; then OWNER=slot-test; fi
[[ "$OWNER" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] || { echo "invalid owner: '$OWNER'" >&2; exit 1; }
printf '127.0.0.1 localhost\n127.0.1.1 %s\n::1 localhost\n' "$UNIT" > "$S/upper/etc/hosts"
# Secrets go in a file only root in the job can read, never on a command line (/proc/*/cmdline is public).
if [ -z "${SLOT_TEST_SCRIPT:-}" ]; then
  install -m 600 -o root -g root "$ENV_FILE" "$S/upper/etc/gh-job.env"; rm -f "$ENV_FILE"
fi
mount -t overlay overlay -o "lowerdir=$LOWER,upperdir=$S/upper,workdir=$S/work" "$S/root"
mkdir -p "$S/root$WORK" "$S/root$CACHE_DIR"
# The runner creates RUNNER_TOOL_CACHE before the cache partition is mounted; give it an empty, owned place.
chown 1001:1001 "$S/root$CACHE_DIR"
read -r JOB_ADDR JOB_GW < <(gh-runner-jobnet up "$ID")
if [ -n "${SLOT_TEST_SCRIPT:-}" ]; then cp "$SLOT_TEST_SCRIPT" "$S/tmp/slot-test.sh"; fi

ARGS=(-q -D "$S/root" --register=no --keep-unit --as-pid2 --link-journal=no
      --console=pipe                 # no terminal: interactive prompts fail fast instead of hanging
      --private-users=pick --private-users-ownership=map
      --capability=all               # effective only inside the job's user namespace
      --private-network              # the netns belongs to the job's user namespace; the veth is moved in below
      --setenv=GH_JOB_IF="gc$ID" --setenv=GH_JOB_ADDR="$JOB_ADDR" --setenv=GH_JOB_GW="$JOB_GW"
      # runc needs an unmasked sysfs in the job's mount namespace to mount sysfs into containers.
      --bind-ro="$S/sysfs:/run/gh-sysfs"
      --resolv-conf=off --bind-ro=/etc/ephemeral-runner/resolv.conf:/etc/resolv.conf
      --timezone=bind --hostname="$UNIT" --chdir=/home/runner
      --bind="$WORK:$WORK:idmap"
      # The shared cache is not bound at start: the job-started hook requests a partition from the
      # actual job's event and watch_cache below binds that partition (first request only).
      --bind="$S/sel:/run/gh-cache-select:idmap"
      --bind-ro="$JOB_FILES/cache-ack.sh:/usr/local/bin/cache-select.sh"
      --bind-ro="$JOB_FILES/cache-select.sh:/run/gh-cache-classify.sh"
      --bind="$S/tmp:/tmp:idmap"     # on disk, not nspawn's small tmpfs
      --bind="$S/docker:/var/lib/docker:idmap"   # overlay2 cannot run on top of overlayfs
      # /nix is shared read-only (writes go through the daemon); the job's uid is not a trusted user.
      --bind-ro=/nix
      --setenv=GIT_TERMINAL_PROMPT=0
      --setenv=GH_RUNNER_CACHE_DIR="$CACHE_DIR"
      --setenv=GH_WORKTREE_MODE="$WORK_MODE"
      --setenv=GH_RUNNER_VCPU="${GH_RUNNER_VCPU:-2}"
      --setenv=GH_RUNNER_MEM_GIB="${GH_RUNNER_MEM_GIB:-4}")
if [ -S /nix/var/nix/daemon-socket/socket ]; then
  # On NixOS /etc/nix/nix.conf is a symlink through /etc/static, which does not resolve in the job.
  ARGS+=(--bind-ro="$(readlink -f /etc/nix/nix.conf):/etc/nix/nix.conf" --setenv=NIX_REMOTE=daemon)
fi
if [[ "$UNIT" == "$UNIT_PREFIX"-cli-2c-* ]]; then
  # Shared 2-vCPU jobs start dockerd on the first connection to /run/docker.sock.
  ENTRY=("$FAST_ENTRY" "${ENTRY[@]:1}")
  ARGS+=(--setenv=GH_DOCKER_START=socket)
  if [ "${GH_RUNNER_METRICS:-}" = 1 ] && [ -d /run/gh-runner-metrics ]; then
    ARGS+=(--bind-ro=/run/gh-runner-metrics)
  fi
fi
while IFS= read -r line; do   # not IFS='=': that drops a trailing '=' of the value
  k="${line%%=*}"
  [[ -z "$k" || "$k" == \#* || "$k" == "$line" ]] || ARGS+=(--setenv="$k=${line#*=}")
done < <(cat "$LOWER/etc/environment" /etc/ephemeral-runner/cache.env)

if [ -e /dev/kvm ]; then ARGS+=(--bind=/dev/kvm); fi
if [ -e /dev/net/tun ]; then ARGS+=(--bind=/dev/net/tun); fi
if [ "$KIND" = gui ]; then
  ARGS+=(--setenv=DISPLAY=:99)
  for d in /dev/dri /dev/dxg; do
    if [ -e "$d" ]; then ARGS+=(--bind="$d"); fi
  done
fi

# nspawn creates the shared /run/systemd/nspawn/root/unix-export while starting, so concurrent starts
# failed with "Mount point ... exists already". Give each job a private tmpfs there, in its own mount
# namespace, and mount the unmasked sysfs in that namespace too. The overlay and the veth exist already.
# nspawn runs in the background; once the job's namespaces exist the job side of the veth is moved in.
# shellcheck disable=SC2016
unshare --mount --propagation private -- \
  bash -c 'mount -t tmpfs -o mode=0755 nspawn /run/systemd/nspawn && mount -t sysfs -o ro sysfs "$0" && exec systemd-nspawn "$@"' "$S/sysfs" \
  "${ARGS[@]}" "${ENTRY[@]}" &
NP=$!
HOST_NET="$(readlink /proc/self/ns/net)"; PID=""
for _ in $(seq 1500); do   # 30 s
  # shellcheck disable=SC2013
  for c in $(cat /proc/$NP/task/*/children 2>/dev/null); do
    n="$(readlink "/proc/$c/ns/net" 2>/dev/null)" || continue
    if [ -n "$n" ] && [ "$n" != "$HOST_NET" ]; then PID="$c"; break 2; fi
  done
  kill -0 "$NP" 2>/dev/null || break
  sleep 0.02
done
[ -n "$PID" ] || { echo "job namespace did not appear" >&2; exit 1; }
ip link set "gc$ID" netns "$PID"
# noVNC (:6080) exists only in the job's namespace; forward it to the host's localhost.
if [ "$KIND" = gui ] && [ -z "${SLOT_TEST_SCRIPT:-}" ]; then
  socat TCP-LISTEN:6080,bind=127.0.0.1,reuseaddr,fork "TCP:${JOB_ADDR%/*}:6080" &
  VNC=$!
fi

# Wait for the cache request and, once, bind that owner's partition into the job's namespace.
# ~/.cache is a real directory bind (some tools refuse symlinks). $S/sel is writable by job root, so host
# root never follows paths there: it reads only a regular file and renames its answer into place.
watch_cache() {
  local class part
  while kill -0 "$NP" 2>/dev/null; do
    if [ -f "$S/sel/request" ] && [ ! -L "$S/sel/request" ]; then
      # shellcheck disable=SC2018
      class="$(timeout 2 head -c 16 "$S/sel/request" | tr -cd 'a-z')"
      case "$class" in main|pr|fork|event) ;; *) echo "cache-select: rejected request '$class'" >&2; return ;; esac
      part="$(gh-runner-cache-part "$CACHE_DIR" "$OWNER" "$class")" || return
      # gh-runner-cache-mount opens without following symlinks and checks the target is under sealed/.
      if gh-runner-cache-mount "$PID" "$CACHE_DIR/sealed" "$part/data" "$CACHE_DIR" "$part/home" /home/runner/.cache; then
        printf '%s\n' "$class" > "$S/done.new" && mv -fT "$S/done.new" "$S/sel/done"
        echo "cache-select: $OWNER/$class"
      fi
      return
    fi
    sleep 0.2
  done
}
watch_cache &
rc=0; wait "$NP" || rc=$?
NP=""
exit "$rc"
