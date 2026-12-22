#!/usr/bin/env bash
# Prepares one shared-cache partition and prints its path (called by gh-runner-slot as host root).
#   gh-runner-cache-part <CACHE_DIR> <ROOT> <owner> <class>
# Layout: $CACHE_DIR/sealed/<owner>/<class>/{data,home}. Only data ($CACHE_DIR) and home (~/.cache)
# are shown to a job. The levels above (sealed, <owner>, <class>) are root-owned 0700, so no path that
# host root resolves goes through a directory a job can write. New partitions are built in a hidden
# temporary directory and renamed into place; existing ones are only checked, never entered.
set -euo pipefail
CACHE_DIR="$1"; ROOT="$2"; OWNER="$3"; CLASS="$4"
[[ "$OWNER" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] || { echo "cache-part: invalid owner '$OWNER'" >&2; exit 1; }
case "$CLASS" in main|pr|fork|event) ;; *) echo "cache-part: invalid class '$CLASS'" >&2; exit 1 ;; esac
CHOWN="${CACHE_PART_CHOWN-1001:1001}"
sealed_dir() {
  [ -d "$1" ] && [ ! -L "$1" ] && [ "$(stat -c %u "$1")" = "$(id -u)" ] && [ "$(stat -c %a "$1")" = 700 ]
}
mk_sealed() { [ -e "$1" ] || [ -L "$1" ] || install -d -m 700 "$1"; sealed_dir "$1" || { echo "cache-part: $1 is not a root-only directory" >&2; exit 1; }; }
mk_sealed "$CACHE_DIR/sealed"
mk_sealed "$CACHE_DIR/sealed/$OWNER"
part="$CACHE_DIR/sealed/$OWNER/$CLASS"
if [ ! -e "$part" ] && [ ! -L "$part" ]; then
  new="$(mktemp -d "$CACHE_DIR/sealed/$OWNER/.new-$CLASS.XXXXXX")"   # 0700
  trap 'rm -rf "$new"' EXIT
  mkdir "$new/data" "$new/home"
  # shellcheck disable=SC2013  # one path per match, none contains spaces
  for d in $(grep -o "=$CACHE_DIR/[^ ]*" "${CACHE_ENV:-/etc/ephemeral-runner/cache.env}" | cut -c$(( ${#CACHE_DIR} + 3 ))-); do
    case "$d" in *..*) continue ;; esac
    mkdir -p "$new/data/$d"
  done
  if [ -d "$ROOT/android-cmdline-tools" ]; then
    mkdir -p "$new/data/android-sdk/cmdline-tools"
    cp -a "$ROOT/android-cmdline-tools" "$new/data/android-sdk/cmdline-tools/latest"
  fi
  [ -n "$CHOWN" ] && chown -R "$CHOWN" "$new/data" "$new/home"
  chmod 700 "$new"
  mv -T "$new" "$part" 2>/dev/null || true
  trap - EXIT; rm -rf "$new"
fi
sealed_dir "$part" || { echo "cache-part: $part is not a root-only directory" >&2; exit 1; }
for d in data home; do
  [ -d "$part/$d" ] && [ ! -L "$part/$d" ] || { echo "cache-part: $part/$d is not a directory" >&2; exit 1; }
done
echo "$part"
