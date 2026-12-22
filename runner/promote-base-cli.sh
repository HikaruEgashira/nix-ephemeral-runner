#!/usr/bin/env bash
# Makes a built base-cli version current.
#   gh-runner-promote-base <state dir>/base-cli.<version>
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
NEW="$1"; BASE="$ROOT/base-cli"
[ -x "$NEW/opt/actions-runner/run.sh" ] || { echo "not a base-cli: $NEW" >&2; exit 1; }
ln -sfn "$NEW" "$BASE.tmp" && mv -T "$BASE.tmp" "$BASE"
# Show the runner at the same path on the host: `container:` jobs mount its externals from there.
mkdir -p /opt/actions-runner
if mountpoint -q /opt/actions-runner; then umount -l /opt/actions-runner; fi
mount --bind -o ro "$NEW/opt/actions-runner" /opt/actions-runner
