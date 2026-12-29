#!/usr/bin/env bash
# Acceptance test of a slot, run inside the job instead of the runner (gh-runner-slot with SLOT_TEST_SCRIPT).
# Runs every check, then exits non-zero if any failed.
# shellcheck disable=SC2015,SC2088  # "A && pass || fail" is intended; "~" appears only in messages
set -u
C="${GH_RUNNER_CACHE_DIR:-/var/lib/gh-runner/cache}"
failures=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
SYNC_MODE=0
if ! sudo -n test -e /run/gh-cache-select/done; then
  SYNC_MODE=1
  mkdir -p "$RUNNER_TOOL_CACHE" && pass "toolcache creatable before the cache is selected" || fail "toolcache not creatable before selection"
  printf '{"repository":{"default_branch":"main"},"pull_request":{"head":{"repo":{"full_name":"someone/fork"}}}}' > /tmp/fork-event.json
  [ -n "${ACTIONS_RUNNER_HOOK_JOB_STARTED:-}" ] && pass "job-started hook is set (${ACTIONS_RUNNER_HOOK_JOB_STARTED})" || fail "job-entry.sh did not set the job-started hook"
  GITHUB_EVENT_NAME=pull_request GITHUB_REF=refs/pull/1/merge GITHUB_REPOSITORY=owner/repo GITHUB_EVENT_PATH=/tmp/fork-event.json \
    bash "${ACTIONS_RUNNER_HOOK_JOB_STARTED:-/usr/local/bin/cache-select.sh}" || fail "cache request not acknowledged"
fi
retry() { local i; for i in 1 2 3; do "$@" && return 0; [ "$i" = 3 ] || sleep $((i * 5)); done; return 1; }
mnt_src() { findmnt -no SOURCE "$1" 2>/dev/null | sed -n 's/.*\[\(.*\)\]/\1/p'; }
cache_src() { mnt_src "$C"; }
class="$(sudo -n cat /run/gh-cache-select/done 2>/dev/null)"
src="$(cache_src)"; home_src="$(mnt_src /home/runner/.cache)"
case "$src" in
  *$C/sealed/*/"$class"/data) pass "shared cache is the '$class' partition ($src)" ;;
  *) fail "shared cache is not a partition (class='$class' src='$src')" ;;
esac
[ "$home_src" = "${src%/data}/home" ] && pass "~/.cache is the same partition" || fail "~/.cache: $(findmnt -no SOURCE /home/runner/.cache)"
case "$home_src/" in
  "$src"/*) fail "~/.cache ($home_src) is inside the job-writable cache ($src)" ;;
  *) [ -n "$home_src" ] && pass "~/.cache is not inside the job-writable cache" || fail "~/.cache is not mounted" ;;
esac
for d in /home/runner/.cache "$C"; do
  if sudo -n test -e "$d/opt/gh-runner" || sudo -n test -e "$d/etc/gh-runner" || sudo -n test -e "$d/gh-runner/runner.conf" || sudo -n test -e "$d/admin-token"; then
    fail "$d shows host files"
  else
    pass "$d shows no host files"
  fi
done
if [ "$class" != main ]; then
  sudo sh -c 'echo main > /run/gh-cache-select/request'; sleep 3
  [ "$(cache_src)" = "$src" ] && [ "$(findmnt -n "$C" | wc -l)" = 1 ] \
    && pass "re-request for main ignored" || fail "re-request changed the cache: $(findmnt -n "$C")"
  case "$(findmnt -rno SOURCE | grep -c '/sealed/[^/]*/main/')" in 0) pass "main partition not mounted" ;; *) fail "main partition mounted" ;; esac
fi
[ "$(nproc)" = "${GH_RUNNER_VCPU:-2}" ] && pass "nproc=$(nproc)" || fail "nproc=$(nproc)"
[ "$(id -un)" = runner ] && [ "$HOME" = /home/runner ] && pass "user=runner home=$HOME" || fail "user=$(id -un) home=$HOME"
sudo -n true && pass "passwordless sudo" || fail "sudo"
touch "$HOME/.cache/.probe-$$" && rm "$HOME/.cache/.probe-$$" && pass "shared ~/.cache writable" || fail "~/.cache"
touch "$RUNNER_TOOL_CACHE/.probe-$$" && rm "$RUNNER_TOOL_CACHE/.probe-$$" && pass "toolcache writable" || fail "toolcache"
s=$(date +%s%N); (exec 3<>/dev/tcp/127.0.0.1/1) 2>/dev/null; ms=$(( ($(date +%s%N)-s)/1000000 ))
[ "$ms" -lt 1000 ] && pass "closed port refused in ${ms}ms" || fail "closed port took ${ms}ms"
retry curl -fsS -o /dev/null https://github.com/robots.txt && pass "internet" || fail "internet"
docker info --format '{{.ServerVersion}} {{.Driver}} {{.CgroupVersion}}' && pass "dockerd running" || { fail "dockerd"; tail -20 /var/log/dockerd.log; }
mkdir -p /tmp/gh-aw && echo hello-tmp > /tmp/gh-aw/x
retry docker run --rm -v /tmp/gh-aw:/data public.ecr.aws/docker/library/alpine:3.20 cat /data/x && pass "bind /tmp into container" || fail "bind /tmp"
retry docker run --rm alpine:3.20 true && pass "docker hub pull via mirror" || fail "docker hub pull"
retry docker pull -q redis:7 >/dev/null
if cid=$(docker run -d -p 16379:6379 redis:7); then
  sleep 2
  ( exec 4<>/dev/tcp/127.0.0.1/16379 && printf 'PING\r\n' >&4 && timeout 3 head -c 7 <&4 | grep -q PONG ) 2>/dev/null \
    && pass "service port on localhost" || fail "service port"
  docker rm -f "$cid" >/dev/null
else
  fail "service container start"
fi
docker network create t-net >/dev/null && docker network rm t-net >/dev/null && pass "docker network create" || fail "docker network"
build_probe() { printf 'FROM alpine:3.20\nRUN echo built\n' | docker buildx build -q -t t:1 - >/dev/null; }
retry build_probe && pass "buildx" || fail "buildx"
NIX=/nix/var/nix/profiles/default/bin/nix
if info=$("$NIX" store info --store daemon 2>&1); then
  echo "$info"
  echo "$info" | grep -q '^Trusted: 0' && pass "nix daemon store as $(id -un) (not trusted)" || fail "nix daemon: $(id -un) is trusted (equivalent to host root)"
else
  echo "$info"; fail "nix daemon store"
fi
touch "${RUSTUP_HOME:-/opt/rustup}/.probe-$$" && rm "${RUSTUP_HOME:-/opt/rustup}/.probe-$$" \
  && touch "${CARGO_HOME:-$HOME/.cargo}/.probe-$$" && rm "${CARGO_HOME:-$HOME/.cargo}/.probe-$$" \
  && pass "rustup/cargo home writable" || fail "rustup/cargo home not writable by $(id -un)"
build="$(mktemp -d)"
printf '#include <openssl/crypto.h>\n#include <stdio.h>\nint main(void) { puts(OpenSSL_version(0)); }\n' > "$build/c.c"
# shellcheck disable=SC2046
gcc "$build/c.c" -o "$build/c" $(pkg-config --cflags --libs openssl) && "$build/c" \
  && pass "C build with pkg-config" || fail "C build with pkg-config"
printf 'fn main() { println!("rust") }\n' > "$build/r.rs"
rustc -o "$build/r" "$build/r.rs" && "$build/r" && cargo clippy --version && cargo fmt --version \
  && pass "default Rust toolchain" || fail "default Rust toolchain"
printf 'package main\nimport "C"\nfunc main() { println("cgo") }\n' > "$build/g.go"
(cd "$build" && GOCACHE="$build/gocache" go run g.go) && pass "Go with cgo" || fail "Go with cgo"
python3 -m venv "$build/venv" && "$build/venv/bin/pip" --version && pass "Python venv" || fail "Python venv"
# Binaries built for other distributions, as setup-* actions and npm packages install them.
retry sh -c "curl -fsSL https://nodejs.org/dist/v24.9.0/node-v24.9.0-linux-x64.tar.xz | tar -xJ -C '$build'" \
  && "$build"/node-v24.9.0-linux-x64/bin/node -e 'console.log(process.version)' \
  && sudo "$build"/node-v24.9.0-linux-x64/bin/node -e 0 \
  && pass "unpatched binary, also with sudo" || fail "unpatched binary"
env -i "$build"/node-v24.9.0-linux-x64/bin/node -e 0 && pass "unpatched binary without an environment" || fail "unpatched binary without an environment"
env -i /bin/bash -c 'ls / >/dev/null && git --version' && env -i /bin/sh -c 'ls / >/dev/null' \
  && pass "shell without PATH" || fail "shell without PATH"
for d in /tmp /var/tmp /dev/shm; do
  touch "$d/.probe-$$" && rm "$d/.probe-$$" && pass "$d writable" || fail "$d not writable"
done
ldd "$build"/node-v24.9.0-linux-x64/bin/node | grep 'not found' && fail "ldd of an unpatched binary" || pass "ldd of an unpatched binary"
retry docker run --rm -v /usr/bin/gh:/usr/bin/gh:ro alpine:3.20 /usr/bin/gh --version \
  && pass "gh runs in a container without /nix" || fail "gh in a container"
# Agent sandboxes chroot into the job's /usr, /lib64 and /etc with /nix/store added.
retry docker run --rm --cap-add SYS_CHROOT -v /dev/null:/host/dev/null -v /usr:/host/usr:ro -v /bin:/host/bin:ro -v /lib64:/host/lib64:ro \
  -v /etc:/host/etc:ro -v /nix/store:/host/nix/store:ro -v "$build/node-v24.9.0-linux-x64:/host/opt/n:ro" alpine:3.20 \
  env -i /usr/sbin/chroot /host /bin/bash -c 'git --version && node --version && /opt/n/bin/node --version' \
  && pass "chroot into the job's system directories" || fail "chroot into the job's system directories"
/opt/actions-runner/run.sh --version && touch /opt/actions-runner/.probe-$$ && rm /opt/actions-runner/.probe-$$ \
  && [ -x /opt/actions-runner/externals/node24/bin/node ] && pass "Actions runner" || fail "Actions runner"
if [ "${DISPLAY:-}" = :99 ]; then
  for c in Xvfb xdpyinfo fluxbox x11vnc websockify google-chrome java; do
    command -v "$c" >/dev/null && pass "GUI command $c" || fail "GUI command $c"
  done
  google-chrome --headless --no-sandbox --dump-dom about:blank 2>/dev/null | grep -q '<html' && pass "Chrome" || fail "Chrome"
fi
rm -rf "$build"
[ "$(grep -c '^-----BEGIN CERTIFICATE-----$' /etc/ssl/certs/ca-certificates.crt)" -gt 100 ] \
  && ! grep -q 'TRUSTED CERTIFICATE' /etc/ssl/certs/ca-certificates.crt \
  && pass "CA bundle has plain certificates only" || fail "CA bundle"
timeout 5 git credential fill </dev/null >/dev/null 2>&1; [ $? -ne 124 ] && pass "git credential does not hang" || fail "git credential hang"
[ -f /etc/fonts/fonts.conf ] && [ -n "$(fc-match -f '%{file}' sans-serif 2>/dev/null)" ] \
  && [ "$(fc-match -f '%{family}' sans-serif)" = "DejaVu Sans" ] \
  && pass "fontconfig and fonts ($(fc-match sans-serif))" || fail "fontconfig or fonts missing"
if sudo awk '$1 == 0 && $2 == 0 { found = 1 } END { exit !found }' /proc/self/uid_map; then
  fail "job root is host root (uid_map: $(tr -s ' ' < /proc/self/uid_map))"
else
  pass "job root is not host root (uid_map: $(tr -s ' ' < /proc/self/uid_map))"
fi
if sudo touch "/nix/store/.gh-probe-$$" 2>/dev/null; then
  sudo rm -f "/nix/store/.gh-probe-$$"; fail "/nix/store writable from job root"
else
  pass "/nix/store not writable from job root"
fi
if sudo test -w /proc/sys/kernel/core_pattern && sudo sh -c ': >> /proc/sys/kernel/core_pattern' 2>/dev/null; then
  fail "/proc/sys/kernel writable from job root"
else
  pass "/proc/sys/kernel not writable from job root"
fi
for p in /etc/gh-runner /etc/ephemeral-runner /run/gh-runner /var/lib/gh-runner/slots /root/.config /opt/gh-runner; do
  sudo test -e "$p" && fail "host path visible: $p" || pass "host path not visible: $p"
done
[ "$(ls /w 2>/dev/null | wc -l)" -le 1 ] && pass "only own work dir under /w" || fail "other jobs' work dirs under /w: $(ls /w | tr '\n' ' ')"
if [ "$SYNC_MODE" = 1 ]; then
  sudo -n rm -rf "$C/home" /home/runner/.cache/escape
  sudo -n ln -sfn / "$C/home" && sudo -n ln -sfn / /home/runner/.cache/escape \
    && echo "planted symlinks to / in the slot-test partition for the next acceptance test"
fi
if [ "$failures" -ne 0 ]; then echo "slot-test: $failures check(s) failed"; exit 1; fi
echo "slot-test: all checks passed"
