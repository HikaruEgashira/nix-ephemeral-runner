#!/usr/bin/env bash
# GUI layer: only the difference on top of the current base-cli (an overlay upper directory).
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
JOB_FILES="${GH_RUNNER_JOB_FILES:?set by the package}"
export SYSTEMD_NSPAWN_UNIFIED_HIERARCHY=1
LAYER="$ROOT/base-gui"; NEW="$ROOT/base-gui.$(date +%Y%m%d%H%M%S)"; WORK="$ROOT/.gui-work"; MNT="$ROOT/.gui-mnt"
CLI_REAL=$(readlink -f "$ROOT/base-cli")

rm -rf "$WORK"; mkdir -p "$NEW" "$WORK" "$MNT"
mount -t overlay overlay -o "lowerdir=$CLI_REAL,upperdir=$NEW,workdir=$WORK" "$MNT"
trap 'if umount "$MNT"; then rm -rf "$NEW"; fi; rm -rf "$WORK"' EXIT

install -m 755 "$JOB_FILES/gui-entry.sh" "$MNT/usr/local/bin/gui-entry.sh"

systemd-nspawn -q -D "$MNT" --resolv-conf=bind-host --register=no --keep-unit \
  --setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -euxc '
export DEBIAN_FRONTEND=noninteractive
curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | gpg --dearmor -o /usr/share/keyrings/google.gpg
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google.gpg] https://dl.google.com/linux/chrome/deb/ stable main" > /etc/apt/sources.list.d/google-chrome.list
apt-get update
apt-get install -y --no-install-recommends \
  xvfb xauth fluxbox x11vnc novnc websockify x11-utils xdotool \
  fonts-noto-cjk fonts-noto-color-emoji fonts-liberation \
  google-chrome-stable openjdk-17-jdk-headless \
  libgbm1 libnss3 libasound2t64 libgtk-3-0 libxss1 libpulse0 libgl1 libegl1
groupadd -f kvm; groupadd -f video
usermod -aG kvm,video runner
apt-get clean; rm -rf /var/lib/apt/lists/*
'
umount "$MNT"; trap - EXIT; rm -rf "$WORK"
echo "$CLI_REAL" > "$NEW.lower"
ln -sfn "$NEW" "$LAYER.tmp" && mv -T "$LAYER.tmp" "$LAYER"

if [ ! -x "$ROOT/android-cmdline-tools/bin/sdkmanager" ]; then
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/t.zip" https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip
  unzip -q "$tmp/t.zip" -d "$tmp" && rm -rf "$ROOT/android-cmdline-tools" && mv "$tmp/cmdline-tools" "$ROOT/android-cmdline-tools"
  rm -rf "$tmp"; chown -R root:root "$ROOT/android-cmdline-tools"
fi
echo "base-gui ready"
