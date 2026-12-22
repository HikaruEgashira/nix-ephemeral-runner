# The runtime layer: Rust binaries for the stateful and syscall-level parts, writeShellApplication
# for one-shot wiring (shellcheck runs on every script at build time), and the files copied into jobs.
{
  lib,
  rustPlatform,
  writeShellApplication,
  runCommand,
  symlinkJoin,
  shellcheck,
  coreutils,
  findutils,
  gnugrep,
  gnused,
  gnutar,
  gzip,
  xz,
  unzip,
  curl,
  wget,
  gnupg,
  jq,
  util-linux,
  iproute2,
  iptables,
  procps,
  systemd,
  socat,
  debootstrap,
}:
let
  version = "0.2.1";

  rust = rustPlatform.buildRustPackage {
    pname = "nix-ephemeral-runner-bin";
    inherit version;
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../Cargo.toml
        ../Cargo.lock
        ../crates
        ../nix/tests/config.json
      ];
    };
    cargoLock.lockFile = ../Cargo.lock;
    meta.mainProgram = "gh-runner-dispatcher";
  };

  # Files that run inside the job (Ubuntu userland), copied into the base or bound read-only.
  jobFiles = runCommand "nix-ephemeral-runner-job-files" { nativeBuildInputs = [ shellcheck ]; } ''
    mkdir -p $out
    for f in job-entry.sh gui-entry.sh cache-ack.sh cache-select.sh slot-test.sh; do
      install -m 755 ${../runner}/$f $out/$f
    done
    shellcheck --severity=warning $out/*.sh
  '';

  app =
    name: file: runtimeInputs:
    writeShellApplication {
      inherit name runtimeInputs;
      text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile file);
      runtimeEnv = {
        GH_RUNNER_JOB_FILES = "${jobFiles}";
        GH_RUNNER_FAST_ENTRY = "${rust}/bin/gh-runner-fast-entry";
        GH_RUNNER_UBUNTU_KEYRING = "${../runner/ubuntu-archive-keyring.gpg}";
      };
    };

  jobnet = app "gh-runner-jobnet" ../runner/jobnet.sh [
    coreutils
    gnugrep
    iproute2
  ];
  cachePart = app "gh-runner-cache-part" ../runner/cache-part.sh [
    coreutils
    gnugrep
  ];
  slotUsage = app "gh-runner-slot-usage" ../runner/slot-usage.sh [ coreutils ];
  promote = app "gh-runner-promote-base" ../runner/promote-base-cli.sh [
    coreutils
    util-linux
  ];
  buildCli = app "gh-runner-build-base-cli" ../runner/build-base-cli.sh [
    coreutils
    gnused
    gnutar
    gzip
    xz
    curl
    wget
    gnupg
    jq
    debootstrap
    systemd
  ];
  accept = app "gh-runner-accept" ../runner/accept.sh [
    coreutils
    systemd
    rust
  ];
  buildGui = app "gh-runner-build-base-gui" ../runner/build-base-gui.sh [
    coreutils
    curl
    unzip
    util-linux
    systemd
  ];
  scripts = [
    jobnet
    cachePart
    slotUsage
    promote
    accept
    buildCli
    buildGui
    (app "gh-runner-netns-up" ../runner/netns-up.sh [
      coreutils
      iproute2
      iptables
      procps
    ])
    (app "gh-runner-slot" ../runner/slot.sh [
      coreutils
      findutils
      gnugrep
      util-linux
      iproute2
      systemd
      socat
      jobnet
      cachePart
      slotUsage
      rust
    ])
    (app "gh-runner-build-base" ../runner/build-base.sh [
      coreutils
      gnugrep
      util-linux
      buildCli
      buildGui
      promote
      accept
    ])
  ];
in
symlinkJoin {
  name = "nix-ephemeral-runner-${version}";
  paths = [ rust ] ++ scripts;
  postBuild = ''
    mkdir -p $out/share/nix-ephemeral-runner
    ln -s ${jobFiles} $out/share/nix-ephemeral-runner/job
  '';
  passthru = {
    inherit rust jobFiles;
    # What a base rootfs is made from. Hashes of the sources, so that other changes do not rebuild it.
    baseSources = map (f: builtins.hashFile "sha256" (../runner + "/${f}")) [
      "build-base-cli.sh"
      "build-base-gui.sh"
      "job-entry.sh"
      "gui-entry.sh"
      "cache-select.sh"
      "ubuntu-archive-keyring.gpg"
    ];
  };
  meta = {
    description = "Ephemeral, per-job GitHub Actions runners on NixOS";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "gh-runner-dispatcher";
  };
}
