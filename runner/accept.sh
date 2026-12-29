#!/usr/bin/env bash
# Runs the acceptance test in a slot started like a job, once per configuration (before the dispatcher
# starts). The configuration names the job roots, so a changed tool is tested too.
# A failure fails the dispatcher's unit, so the deployment can go back to the previous system
# generation instead of running jobs in a broken environment.
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
CONFIG="${GH_RUNNER_CONFIG:-/etc/ephemeral-runner/config.json}"
SCRIPT="${GH_RUNNER_JOB_FILES:?set by the package}/slot-test.sh"
key="$(readlink -f "$CONFIG") $JOB_ROOT ${JOB_ROOT_GUI:-}"
if [ "$(cat "$ROOT/accepted" 2>/dev/null)" = "$key" ]; then echo "already accepted"; exit 0; fi
gh-runner-dispatcher slot-test --config "$CONFIG" --script "$SCRIPT"
if [ -n "${JOB_ROOT_GUI:-}" ]; then
  gh-runner-dispatcher slot-test --config "$CONFIG" --script "$SCRIPT" --kind gui
fi
printf '%s\n' "$key" > "$ROOT/accepted.new"
mv -f "$ROOT/accepted.new" "$ROOT/accepted"
