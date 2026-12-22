#!/usr/bin/env bash
# Builds a new CLI base rootfs version (Ubuntu 24.04 with the tools of GitHub-hosted images that CI
# commonly needs, Docker, and the Actions runner) and writes its path to BASE_CLI_OUT. Jobs run as `runner` (uid 1001).
# Docker Engine runs per job (job-entry.sh), so every path a job passes to `docker run -v` just works.
set -euo pipefail
# shellcheck source=/dev/null
source "${GH_RUNNER_CONF:-/etc/ephemeral-runner/runner.conf}"
JOB_FILES="${GH_RUNNER_JOB_FILES:?set by the package}"
export SYSTEMD_NSPAWN_UNIFIED_HIERARCHY=1
NEW="$ROOT/base-cli.$(date +%Y%m%d%H%M%S)"
trap 'rm -rf "$NEW" "$NEW.inputs"' ERR

# debootstrap cannot pass wget options; short timeouts and retries go through WGETRC. wget tries every
# address of the archive in turn, so without an IPv6 route its 12 IPv6 addresses cost 3 minutes per package.
WGETRC="$(mktemp)"; export WGETRC
printf 'prefer_family = IPv4\nconnect_timeout = 15\nread_timeout = 20\ntries = 6\nwaitretry = 2\nretry_connrefused = on\n' > "$WGETRC"
# The archive is plain HTTP: refuse it unless the Release file is signed with the Ubuntu archive key
# (F6EC B376 2474 EDA9 D21B  7022 8719 20D1 991B C93C). apt in the new root checks its own downloads.
debootstrap --keyring="${GH_RUNNER_UBUNTU_KEYRING:?set by the package}" --force-check-gpg \
  --variant=minbase --components=main,universe \
  --include=ca-certificates,curl,gnupg,sudo,locales,tzdata \
  noble "$NEW" http://archive.ubuntu.com/ubuntu
rm -f "$WGETRC"; unset WGETRC

in_root() { systemd-nspawn -q -D "$NEW" --resolv-conf=bind-host --register=no --keep-unit \
  --setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -euxc "$1"; }

in_root '
export DEBIAN_FRONTEND=noninteractive
cat > /etc/apt/sources.list <<EOF
deb http://archive.ubuntu.com/ubuntu noble main universe
deb http://archive.ubuntu.com/ubuntu noble-updates main universe
deb http://security.ubuntu.com/ubuntu noble-security main universe
EOF
install -d -m 755 /etc/apt/keyrings
# GitHub CLI
curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/gh.gpg
echo "deb [signed-by=/etc/apt/keyrings/gh.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/gh.list
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" > /etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y --no-install-recommends \
  build-essential ca-certificates cmake curl file gettext gh git gnupg golang-go jq lsb-release \
  pipx python3 python3-pip python3-venv python3-dev rsync rustup shellcheck unzip wget xz-utils zip \
  libicu74 libpython3.12t64 \
  git-lfs yq zstd p7zip-full time parallel pkg-config ninja-build autoconf automake libtool \
  openssh-client iproute2 iputils-ping dnsutils netcat-openbsd libssl-dev zlib1g-dev libffi-dev \
  software-properties-common iptables \
  fontconfig fonts-liberation \
  docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
ldconfig
add-apt-repository -y ppa:git-core/ppa
apt-get update && apt-get install -y --no-install-recommends git
locale-gen en_US.UTF-8
groupadd -f kvm
useradd -m -u 1001 -s /bin/bash -G docker,kvm runner
echo "runner ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/runner
apt-get clean; rm -rf /var/lib/apt/lists/*
'

NODE_FULL=$(curl -fsSL https://nodejs.org/dist/index.json | jq -r --arg m "v$NODE_VERSION." '[.[]|select(.version|startswith($m))][0].version')
curl -fsSL "https://nodejs.org/dist/$NODE_FULL/node-$NODE_FULL-linux-x64.tar.xz" \
  | tar -xJ -C "$NEW/usr/local" --strip-components=1 --exclude CHANGELOG.md --exclude LICENSE --exclude README.md
curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-amd64.tar.gz" | tar -xz -C "$NEW/usr/local"
ln -sf /usr/local/go/bin/go /usr/local/go/bin/gofmt "$NEW/usr/local/bin/"

in_root '
corepack enable
export RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo
rustup default stable && rustup component add clippy rustfmt
mkdir -p /opt/rustup /opt/cargo
chown -R runner:runner /opt/rustup /opt/cargo
install -d -o runner -g runner /home/runner/.cargo /home/runner/.cargo/registry
# AWS CLI v2
curl -fsSL -o /tmp/awscli.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
unzip -q /tmp/awscli.zip -d /tmp && /tmp/aws/install && rm -rf /tmp/aws /tmp/awscli.zip
'

# Host-specific additions (services.ephemeral-runner.base.extraSetup).
if [ -s /etc/ephemeral-runner/base-extra.sh ]; then in_root "$(cat /etc/ephemeral-runner/base-extra.sh)"; fi

RV=$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/actions/runner/releases/latest | sed 's#.*/tag/v##')
[[ "$RV" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "runner version not found: $RV" >&2; exit 1; }
mkdir -p "$NEW/opt/actions-runner"
curl -fsSL "https://github.com/actions/runner/releases/download/v$RV/actions-runner-linux-x64-$RV.tar.gz" | tar -xz -C "$NEW/opt/actions-runner"
in_root 'DEBIAN_FRONTEND=noninteractive /opt/actions-runner/bin/installdependencies.sh; apt-get clean; rm -rf /var/lib/apt/lists/*'
echo "$RV" > "$NEW/opt/actions-runner/.version"
cat > "$NEW/opt/actions-runner/.env" <<EOF
LANG=C.UTF-8
RUSTUP_HOME=/opt/rustup
PATH=/nix/var/nix/profiles/default/bin:/opt/cargo/bin:$CACHE_DIR/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EOF

install -m 755 "$JOB_FILES/job-entry.sh" "$NEW/usr/local/bin/job-entry.sh"
install -m 755 "$JOB_FILES/cache-select.sh" "$NEW/usr/local/bin/cache-select.sh"
mkdir -p "$NEW/etc/docker"
cat > "$NEW/etc/docker/daemon.json" <<EOF
{
  "registry-mirrors": ["http://$SERVICE_ADDR:$MIRROR_PORT"],
  "log-driver": "local",
  "dns": ["1.1.1.1", "8.8.8.8"]
}
EOF

printf '%s\n' "${BASE_INPUTS:-unknown}" > "$NEW.inputs"
trap - ERR
printf '%s\n' "$NEW" > "${BASE_CLI_OUT:?}"
echo "base-cli candidate $NEW (runner v$RV)"
