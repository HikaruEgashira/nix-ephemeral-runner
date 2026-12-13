#!/usr/bin/env bash
# Classifies the job that the runner actually received and requests the matching cache partition:
#   main   push or schedule on the default branch
#   pr     pull_request from the same repository, merge_group, workflow_dispatch, other branches
#   fork   pull_request from a fork
#   event  everything else (issue_comment, workflow_run, pull_request_target, tags, ...), which often
#          runs with secrets and must not read what fork pull requests wrote
# The hook runs before any step of the job, so the job cannot forge the class. The host accepts only
# the first request. A JIT runner is bound to a label, not a job, hence the decision is made here.
set -euo pipefail
SEL=/run/gh-cache-select
ev="${GITHUB_EVENT_NAME:-}"; ref="${GITHUB_REF:-}"; repo="${GITHUB_REPOSITORY:-}"
payload="${GITHUB_EVENT_PATH:-/dev/null}"
def="$(jq -r '.repository.default_branch // empty' "$payload" 2>/dev/null || true)"
case "$ev" in
  push|schedule)
    if [ -n "$def" ] && [ "$ref" = "refs/heads/$def" ]; then class=main
    elif [ "$ev" = push ] && [[ "$ref" != refs/heads/* ]]; then class=event
    else class="pr"; fi ;;
  pull_request|pull_request_review|pull_request_review_comment)
    head="$(jq -r '.pull_request.head.repo.full_name // empty' "$payload" 2>/dev/null || true)"
    if [ -n "$head" ] && [ "$head" = "$repo" ]; then class="pr"; else class="fork"; fi ;;
  merge_group|workflow_dispatch) class="pr" ;;
  *) class=event ;;
esac
sudo -n test -d "$SEL" || { echo "cache-select: $SEL missing; running without the shared cache"; exit 0; }
sudo -n sh -c "printf '%s\n' '$class' > $SEL/request.tmp && mv $SEL/request.tmp $SEL/request" || { echo "cache-select: could not write the request to $SEL; running without the shared cache"; exit 0; }
for _ in $(seq 600); do sudo -n test -e "$SEL/done" && break; sleep 0.1; done
if sudo -n test -e "$SEL/done"; then
  echo "cache-select: shared cache '$(sudo -n cat "$SEL/done")' ($ev $ref)"
else
  echo "cache-select: the host did not mount the cache within 60 s; running without it"
fi

shared="${GH_RUNNER_CACHE_DIR:-/var/lib/gh-runner/cache}/cargo"
mkdir -p "$shared/registry/index" "$shared/registry/cache" "$shared/git" "$shared/bin" "/home/runner/.cargo/registry"
for p in registry/index registry/cache git bin; do
  [ -e "/home/runner/.cargo/$p" ] || ln -s "$shared/$p" "/home/runner/.cargo/$p"
done
