#!/usr/bin/env bash
# The runner's job-started hook. Requests the cache partition for the actual job (gh-cache-classify)
# and fails the job unless the host acknowledged exactly that partition.
set -euo pipefail
bash /run/gh-cache-classify.sh
selection=/run/gh-cache-select
requested="$(sudo -n cat "$selection/request")"
case "$requested" in main|pr|fork|event) ;; *) exit 1 ;; esac
acknowledged="$(sudo -n cat "$selection/done")"
[ "$requested" = "$acknowledged" ] || { echo 'cache-select: wrong partition' >&2; exit 1; }
