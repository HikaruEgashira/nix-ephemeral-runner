# The root filesystem of a job: a directory of symlinks into the Nix store, with real files only where a
# program refuses a symlink or a file it does not own. Slots mount an overlay on it and bind /nix, so
# there is no image to build, promote or refresh: a host deployment changes the store path.
{
  lib,
  pkgs,
  jobFiles,
  cargoBin,
  gui ? false,
  extraPackages ? [ ],
  extraLibraries ? [ ],
}:
let
  # `gh` is mounted from /usr/bin into containers that have no /nix, so it must not need a loader.
  gh = pkgs.gh.overrideAttrs (old: {
    env = (old.env or { }) // {
      CGO_ENABLED = "0";
    };
    doCheck = false;
  });

  # Programs that clear the environment must still find their libraries, so the default is a path in /usr,
  # which agent sandboxes mount too.
  nix-ld = pkgs.nix-ld.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace src/main.rs --replace-fail /run/current-system/sw/share/nix-ld /usr/share/nix-ld
    '';
  });

  packages =
    (with pkgs; [
      # Has the usual default PATH; bashInteractive finds no command without PATH.
      bashInteractiveFHS
      coreutils
      findutils
      diffutils
      gnugrep
      gnused
      gawk
      gnupatch
      less
      file
      which
      time
      parallel
      procps
      psmisc
      util-linux
      shadow
      hostname
      getent
      kmod
      ncurses
      libcap
      attr
      acl

      gnutar
      gzip
      bzip2
      xz
      zstd
      zip
      unzip
      p7zip
      rsync
      libarchive

      cacert
      curl
      wget
      openssl
      gnupg
      openssh
      iproute2
      iptables
      iputils
      dnsutils
      netcat-openbsd

      git
      git-lfs
      jq
      yq
      shellcheck
      awscli2

      gcc
      binutils
      gnumake
      cmake
      ninja
      ccache
      pkg-config-unwrapped
      autoconf
      automake
      libtool
      m4
      gettext
      perl

      nodejs_22
      pnpm
      yarn
      go
      rustup
      (python3.withPackages (p: [ p.pip ]))
      pipx

      docker
      fontconfig
    ])
    ++ lib.optionals gui (
      with pkgs;
      [
        xvfb
        xauth
        xdpyinfo
        fluxbox
        x11vnc
        python3Packages.websockify
        xdotool
        chromium
        jdk17_headless
      ]
    )
    ++ extraPackages;

  # What unpatched binaries (setup-node, setup-python, Playwright browsers, npm prebuilds) load. nix-ld
  # is at the FHS loader path and gives these to them only; programs from the store ignore them.
  libraries =
    (with pkgs; [
      stdenv.cc.cc
      zlib
      zstd
      bzip2
      xz
      openssl
      curl
      libffi
      libxml2
      libxcrypt-legacy
      libyaml
      readline
      ncurses
      sqlite
      gdbm
      libuuid
      icu
      attr
      acl
      systemdMinimal

      glib
      nss
      nspr
      atk
      at-spi2-atk
      at-spi2-core
      cups
      dbus
      libdrm
      expat
      libxkbcommon
      libgbm
      libGL
      pango
      cairo
      gdk-pixbuf
      gtk3
      alsa-lib
      fontconfig
      freetype
      libx11
      libxcb
      libxcomposite
      libxcursor
      libxdamage
      libxext
      libxfixes
      libxi
      libxrandr
      libxrender
      libxtst
      libxscrnsaver
      libxshmfence
      libxkbfile
      libsecret
      krb5
    ])
    ++ extraLibraries;

  # Headers and pkg-config files for builds outside `nix develop`.
  development = with pkgs; [
    openssl
    zlib
    libffi
  ];

  bin = pkgs.buildEnv {
    name = "job-bin";
    # The first package that has a command wins.
    paths = map lib.getBin packages;
    pathsToLink = [
      "/bin"
      "/sbin"
    ];
    ignoreCollisions = true;
  };
  lib' = pkgs.buildEnv {
    name = "job-lib";
    paths = map lib.getLib libraries;
    pathsToLink = [ "/lib" ];
    ignoreCollisions = true;
    postBuild = "ln -s ${pkgs.stdenv.cc.bintools.dynamicLinker} $out/lib/ld.so";
  };
  dev = pkgs.buildEnv {
    name = "job-dev";
    paths = map lib.getDev development ++ map lib.getLib development;
    pathsToLink = [
      "/lib"
      "/include"
    ];
    ignoreCollisions = true;
  };
  # A toolchain without a download. rustup installs what a workflow or rust-toolchain.toml names.
  rust = pkgs.buildEnv {
    name = "job-rust";
    paths = with pkgs; [
      rustc
      cargo
      clippy
      rustfmt
    ];
  };
  fonts = pkgs.makeFontsConf {
    includes = [ "${pkgs.fontconfig.out}/etc/fonts/conf.d" ];
    fontDirectories = with pkgs; [
      dejavu_fonts
      liberation_ttf
      noto-fonts-cjk-sans
      noto-fonts-color-emoji
      ipafont
      wqy_zenhei
      freefont_ttf
      tlwg
      unifont
    ];
  };

  path = "${cargoBin}:/usr/local/bin:/usr/bin:/bin";
  environment = {
    PATH = "/nix/var/nix/profiles/default/bin:${path}";
    LANG = "C.UTF-8";
    LOCALE_ARCHIVE = "${pkgs.glibcLocales}/lib/locale/locale-archive";
    TZDIR = "${pkgs.tzdata}/share/zoneinfo";
    RUSTUP_HOME = "/opt/rustup";
    # The runner keeps its registration here; agent sandboxes hide this path.
    RUNNER_ROOT = "/opt/actions-runner";
    NIX_LD = pkgs.stdenv.cc.bintools.dynamicLinker;
    NIX_LD_LIBRARY_PATH = "${lib'}/lib";
    PKG_CONFIG_PATH = "${dev}/lib/pkgconfig";
    C_INCLUDE_PATH = "${dev}/include";
    CPLUS_INCLUDE_PATH = "${dev}/include";
    LIBRARY_PATH = "${dev}/lib";
    ImageOS = "ubuntu24";
    ImageVersion = "self-hosted";
  };

  files = {
    "etc/environment" = lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${v}\n") environment);
    "etc/passwd" = ''
      root:x:0:0:root:/root:/bin/bash
      nobody:x:65534:65534:nobody:/nonexistent:/usr/bin/nologin
      runner:x:1001:1001::/home/runner:/bin/bash
    '';
    "etc/group" = ''
      root:x:0:
      tty:x:5:
      video:x:44:runner
      docker:x:999:runner
      kvm:x:993:runner
      runner:x:1001:
      nogroup:x:65534:
    '';
    "etc/shadow" = "root:!:1::::::\nrunner:!:1::::::\n";
    "etc/nsswitch.conf" = "passwd: files\ngroup: files\nshadow: files\nhosts: files dns\n";
    "etc/shells" = "/bin/sh\n/bin/bash\n/usr/bin/bash\n";
    "etc/os-release" =
      "ID=nixos\nNAME=NixOS\nPRETTY_NAME=\"nix-ephemeral-runner (NixOS ${lib.trivial.release})\"\nVERSION_ID=\"${lib.trivial.release}\"\n";
    # @actions/tool-cache picks prebuilt Python and Ruby by this version. Their builds for 24.04 run through nix-ld.
    "etc/lsb-release" = "DISTRIB_ID=Ubuntu\nDISTRIB_RELEASE=24.04\nDISTRIB_CODENAME=noble\n";
    "etc/sudoers" = ''
      Defaults secure_path="/nix/var/nix/profiles/default/bin:${path}"
      Defaults env_keep += "NIX_LD NIX_LD_LIBRARY_PATH NIX_REMOTE LOCALE_ARCHIVE TZDIR"
      root ALL=(ALL:ALL) NOPASSWD: ALL
      runner ALL=(ALL:ALL) NOPASSWD: ALL
    '';
    "etc/sudo.conf" = ''
      Plugin sudoers_policy /usr/libexec/sudo/sudoers.so
      Plugin sudoers_io /usr/libexec/sudo/sudoers.so
      Path noexec /usr/libexec/sudo/sudo_noexec.so
      Set disable_coredump false
    '';
    "etc/pam.d/other" = ''
      auth sufficient ${pkgs.linux-pam}/lib/security/pam_rootok.so
      auth required ${pkgs.linux-pam}/lib/security/pam_deny.so
      account required ${pkgs.linux-pam}/lib/security/pam_permit.so
      session required ${pkgs.linux-pam}/lib/security/pam_permit.so
      password required ${pkgs.linux-pam}/lib/security/pam_deny.so
    '';
  };
in
pkgs.runCommand "ephemeral-runner-job-root${lib.optionalString gui "-gui"}"
  {
    passthru = {
      inherit packages libraries environment;
    };
    # Every real file is written here once; /nix/store is on the host, shared by all jobs.
    preferLocalBuild = true;
  }
  ''
    mkdir -p $out/{dev,etc/ssl/certs,etc/fonts,etc/nix,home/runner,mnt,nix,opt/actions-runner,opt/rustup/toolchains,proc,root,run,srv,sys,tmp,w}
    mkdir -p $out/usr/{bin,include,lib,lib64,libexec/sudo,libexec/docker,local/bin,local/lib,local/share,share} $out/var/{cache,db/sudo,empty,lib/docker,log,tmp}
    ln -s usr/bin $out/bin
    ln -s usr/bin $out/sbin
    ln -s bin $out/usr/sbin
    ln -s usr/lib $out/lib
    ln -s usr/lib64 $out/lib64
    ln -s ../run $out/var/run

    for d in sbin bin; do
      if [ -d ${bin}/$d ]; then cp -P --remove-destination ${bin}/$d/* $out/usr/bin/; fi
    done
    ln -sf bash $out/usr/bin/sh
    install -m 755 ${gh}/bin/.gh-wrapped $out/usr/bin/gh
    ln -s ${pkgs.tzdata}/share/zoneinfo $out/usr/share/zoneinfo
    # Workflows check downloaded binaries with ldd: show what they get when they run.
    rm -f $out/usr/bin/ldd
    printf '#!/bin/bash\nLD_LIBRARY_PATH="$NIX_LD_LIBRARY_PATH''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" exec ${lib.getBin pkgs.glibc}/bin/ldd "$@"\n' > $out/usr/bin/ldd
    chmod 755 $out/usr/bin/ldd
    ln -s ${pkgs.docker}/libexec/docker/cli-plugins $out/usr/libexec/docker/cli-plugins

    # Real files: sudo checks the owner of its plugins and /nix is not ID-mapped. The slot adds the
    # setuid binary, which the store cannot hold.
    rm -f $out/usr/bin/sudo $out/usr/bin/sudoedit
    cp -L ${pkgs.sudo}/libexec/sudo/*.so $out/usr/libexec/sudo/

    ln -s ${nix-ld}/libexec/nix-ld $out/usr/lib64/ld-linux-x86-64.so.2
    ln -s ${lib'} $out/usr/share/nix-ld
    # The default bundle has `TRUSTED CERTIFICATE` blocks, which gh-aw's sandbox and other PEM readers refuse.
    cp -L ${pkgs.cacert}/etc/ssl/certs/ca-no-trust-rules-bundle.crt $out/etc/ssl/certs/ca-certificates.crt
    ln -s ca-certificates.crt $out/etc/ssl/certs/ca-bundle.crt
    ln -s certs/ca-certificates.crt $out/etc/ssl/cert.pem
    cp -L ${fonts} $out/etc/fonts/fonts.conf
    cp ${pkgs.iana-etc}/etc/{protocols,services} $out/etc/
    touch $out/etc/resolv.conf $out/etc/hosts $out/etc/nix/nix.conf

    ln -s ${pkgs.github-runner}/bin/run.sh $out/opt/actions-runner/run.sh
    ln -s ${pkgs.github-runner}/lib/externals $out/opt/actions-runner/externals
    ln -s ${rust} $out/opt/rustup/toolchains/nix
    printf 'version = "12"\ndefault_toolchain = "nix"\nprofile = "minimal"\n\n[overrides]\n' > $out/opt/rustup/settings.toml
    install -m 755 ${jobFiles}/cache-select.sh $out/usr/local/bin/cache-select.sh
    ${lib.optionalString gui ''
      ln -s ${pkgs.novnc}/share/webapps/novnc $out/usr/share/novnc
      ln -s chromium $out/usr/bin/google-chrome
    ''}
    ${lib.concatStrings (
      lib.mapAttrsToList (name: text: ''
        mkdir -p "$out/$(dirname ${name})"
        cp ${pkgs.writeText (baseNameOf name) text} $out/${name}
      '') files
    )}
    chmod 440 $out/etc/sudoers
  ''
