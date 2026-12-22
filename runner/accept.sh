#!/usr/bin/env bash
# Runs the acceptance test in a slot started like a job, and remembers what passed.
#   gh-runner-accept              the installed tools on the current base (before the dispatcher starts)
#   gh-runner-accept <base-cli>   a base that is not current yet
#   gh-runner-accept --gui        the current GUI base
# A failure before the dispatcher starts fails its unit, so the deployment can go back to the previous
# system generation instead of running jobs in a broken environment.
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
CONFIG="${GH_RUNNER_CONFIG:-/etc/ephemeral-runner/config.json}"
SCRIPT="${GH_RUNNER_JOB_FILES:?set by the package}/slot-test.sh"
check() { gh-runner-dispatcher slot-test --config "$CONFIG" --script "$SCRIPT" --base "$@"; }
case "${1:-}" in
  --gui) check "$(readlink -f "$ROOT/base-cli")" --kind gui; exit ;;
  ?*) check "$1"; exit ;;
esac
if [ ! -e "$ROOT/base-cli" ]; then echo "no base yet: nothing to accept"; exit 0; fi
base="$(readlink -f "$ROOT/base-cli")"
key="$(readlink -f "$CONFIG") $base"
if [ "$(cat "$ROOT/accepted" 2>/dev/null)" = "$key" ]; then echo "already accepted"; exit 0; fi
check "$base"
printf '%s\n' "$key" > "$ROOT/accepted.new"
mv -f "$ROOT/accepted.new" "$ROOT/accepted"
