{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.ephemeral-runner;
  erlib = import ./lib.nix { inherit lib; };
  inherit (lib) mkOption types;
  pkg = cfg.package;
  net = erlib.network cfg;
  slice = erlib.slice cfg;
  configFile = pkgs.writeText "ephemeral-runner.json" (
    builtins.toJSON (
      erlib.dispatcherConfig {
        inherit cfg;
        slot = "${pkg}/bin/gh-runner-slot";
      }
    )
  );
  # The base rootfs is rebuilt only when what goes into it changes (the build
  # scripts, the in-job files, the tool versions). Nix computes the digest.
  baseInputs = builtins.hashString "sha256" (
    builtins.toJSON {
      scripts = pkg.baseSources;
      inherit (cfg.base) nodeVersion goVersion extraSetup;
      gui = cfg.gui.enable;
      mirror = "${net.serviceAddress}:${toString cfg.mirror.port}";
    }
  );
  tools = with pkgs; [
    bash
    coreutils
    findutils
    gnugrep
    gnused
    gawk
    util-linux
    iproute2
    iptables
    procps
    systemd
    pkg
  ];
  # A base build runs beside jobs and must not slow them down.
  quiet = {
    Nice = 15;
    CPUWeight = 10;
    IOWeight = 10;
    IOSchedulingClass = "idle";
  };
  num = types.either types.int types.float;
  # Jobs put /nix/var/nix/profiles/default/bin first on PATH; install-nix actions then find Nix and skip.
  jobNix = pkgs.buildEnv {
    name = "ephemeral-runner-job-nix";
    paths = [
      pkgs.nix
      pkgs.cachix
    ];
  };
in
{
  options.services.ephemeral-runner = {
    enable = lib.mkEnableOption "ephemeral, per-job GitHub Actions runners";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { }";
      description = "Package with the dispatcher, the slot tools and the in-job files.";
    };

    owners = mkOption {
      type = types.listOf types.str;
      example = [ "my-org" ];
      description = "Repository owners whose jobs this host runs. The broker enforces the same list.";
    };

    labelPrefix = mkOption {
      type = types.strMatching "[a-z0-9-]*";
      default = "self-";
      description = "Prefix of every label: `<prefix><N>vcpu-<os>[-gui|-agent]`.";
    };
    labelOs = mkOption {
      type = types.str;
      default = "ubuntu-2404";
      description = "OS part of the labels. The base rootfs is Ubuntu 24.04.";
    };

    sizes = mkOption {
      type = types.listOf types.ints.positive;
      default = [ 2 4 8 16 ];
      description = "vCPU counts offered as CLI labels.";
    };
    memPerVcpuGiB = mkOption {
      type = num;
      default = 2;
      description = "`MemoryMax` per vCPU of dedicated sizes.";
    };
    reservePerVcpuGiB = mkOption {
      type = num;
      default = 1;
      description = "What a dedicated size subtracts from the memory budget per vCPU (measured use, not the limit).";
    };

    growthPerVcpuGiB = mkOption {
      type = num;
      default = cfg.memPerVcpuGiB;
      defaultText = lib.literalExpression "config.services.ephemeral-runner.memPerVcpuGiB";
      description = "Memory per vCPU a dedicated job is expected to reach while it warms up. The default, its limit, is safe but keeps other jobs waiting for memory that is rarely used.";
    };

    shared = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Run 2-vCPU CLI jobs on shared CPUs (CPUQuota=200%) instead of dedicated ones.";
      };
      reserveGiB = mkOption {
        type = num;
        default = 1;
        description = "Budget reserved per shared 2-vCPU job.";
      };
      max = mkOption {
        type = types.ints.unsigned;
        default = 32;
        description = "Concurrent shared 2-vCPU jobs.";
      };
      warmupSec = mkOption {
        type = types.ints.unsigned;
        default = 20;
        description = "Seconds a new shared job counts as its full reservation against the host floor.";
      };
      cpuWeight = mkOption {
        type = types.ints.positive;
        default = 50;
        description = "CPUWeight of shared 2-vCPU jobs.";
      };
    };

    agent = {
      sizes = mkOption {
        type = types.listOf types.ints.positive;
        default = [ ];
        example = [ 2 4 ];
        description = "vCPU counts offered as `-agent` labels: shared CPU (CPUQuota=N*100%), low CPUWeight, for jobs that wait on remote services.";
      };
      memMaxGiB = mkOption {
        type = num;
        default = 6;
        description = "`MemoryMax` of agent jobs.";
      };
      reserveGiB = mkOption {
        type = num;
        default = 2;
        description = "Budget reserved per agent job.";
      };
      growthGiB = mkOption {
        type = num;
        default = cfg.agent.memMaxGiB;
        defaultText = lib.literalExpression "config.services.ephemeral-runner.agent.memMaxGiB";
        description = "Memory an agent job is expected to reach while it warms up.";
      };
      max = mkOption {
        type = types.ints.unsigned;
        default = 20;
        description = "Concurrent agent jobs.";
      };
      cpuWeight = mkOption {
        type = types.ints.positive;
        default = 20;
        description = "CPUWeight of agent jobs.";
      };
    };

    gui = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Offer `-gui` labels (Xvfb, Chrome, Android cmdline-tools, noVNC).";
      };
      sizes = mkOption {
        type = types.listOf types.ints.positive;
        default = [ 4 ];
        description = "vCPU counts offered as `-gui` labels.";
      };
      max = mkOption {
        type = types.ints.unsigned;
        default = 1;
        description = "Concurrent GUI jobs (noVNC is forwarded from one job at a time).";
      };
    };

    cpus = mkOption {
      type = types.listOf types.ints.unsigned;
      example = lib.literalExpression "lib.range 0 31";
      description = "CPU numbers runners may use. Dedicated sizes take distinct CPUs from this pool.";
    };

    memory = {
      budgetGiB = mkOption {
        type = num;
        description = "Sum of reservations of all running jobs; also the slice's `MemoryMax`.";
      };
      floorGiB = mkOption {
        type = num;
        default = 12;
        description = "`MemAvailable` that must remain after the increments of starting units and the new one.";
      };
      warmupSec = mkOption {
        type = types.ints.unsigned;
        default = 180;
        description = "Seconds a new dedicated or agent unit counts as its full expected growth.";
      };
      highMarginGiB = mkOption {
        type = num;
        default = 4;
        description = "The slice's `MemoryHigh` is the budget minus this margin.";
      };
    };

    io.weight = mkOption {
      type = types.ints.between 1 10000;
      default = 50;
      description = "`IOWeight` of the slice that holds all jobs, against 100 for the host's other slices. It has an effect only on a disk whose IO scheduler or iocost settings apply weights (see README).";
    };

    pressure = {
      cpuSomeAvg10Max = mkOption {
        type = num;
        default = 50;
        description = "Host CPU PSI `some avg10` (%) at or above which a job starts only if its vCPUs were idle lately.";
      };
      memoryFullAvg10Max = mkOption {
        type = num;
        default = 1;
        description = "Host memory PSI `full avg10` (%) that stops starts unless a unit has hit MemoryMax, its `some avg10` reaches this threshold and host and slice have room.";
      };
      ioFullAvg10Max = mkOption {
        type = num;
        default = 5;
        description = "Host IO PSI `full avg10` (%) at or above which no job starts, except one every four seconds while it falls.";
      };
    };

    jitParallelism = mkOption {
      type = types.ints.between 1 8;
      default = 4;
      description = "JIT requests per scheduling round are bounded by four times this value.";
    };
    repoCpuShare = mkOption {
      type = types.numbers.between 0 1;
      default = 1.0;
      description = "Share of the CPU pool one non-priority repository may hold in dedicated sizes while other repositories wait.";
    };
    priorityRepos = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "my-org/*" ];
      description = "Repository globs scheduled first and exempt from `repoCpuShare`.";
    };
    headWaitSec = mkOption {
      type = types.ints.unsigned;
      default = 60;
      description = "Seconds after which a waiting job goes before newer ones and, if it lacks room, keeps smaller jobs from taking it.";
    };
    metrics.repos = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "my-org/dashboard" ];
      description = "Repositories whose 2-vCPU jobs see five-minute admission metrics read-only at /run/gh-runner-metrics/2vcpu.json. Empty: no metrics.";
    };
    metrics.revision = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Commit recorded as `revision` in each metrics sample. The flake's module sets it to the flake's own commit, or null when the tree is dirty.";
    };
    branchCaps = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            repos = mkOption { type = types.listOf types.str; };
            branchPrefix = mkOption { type = types.str; };
            max = mkOption { type = types.ints.unsigned; };
          };
        }
      );
      default = [ ];
      description = "Caps on concurrent jobs of branches with a prefix in given repositories. They hold even when the host is idle; see `branchShares`.";
    };
    branchShares = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            repos = mkOption {
              type = types.listOf types.str;
              description = "Repositories (`owner/name`) whose branches form the group, priority repositories included.";
            };
            branchPrefix = mkOption {
              type = types.str;
              description = "Prefix of the group's branches.";
            };
            cpuShare = mkOption {
              type = types.numbers.between 0 1;
              description = "Share of `cpus` the group may hold while other jobs wait, counted in the vCPUs of the labels.";
            };
          };
        }
      );
      default = [ ];
      example = [
        {
          repos = [ "my-org/app" ];
          branchPrefix = "renovate/";
          cpuShare = 0.25;
        }
      ];
      description = ''
        Branch groups (for example bot branches) that keep to a share of the CPU pool while a job outside the
        group, of any repository or branch, waits for a runner. All sizes count: shared, agent and dedicated.
        Without such a job there is no limit. Running jobs are not stopped, and a group that holds nothing may
        start one job larger than its share.
      '';
    };

    jobNixProfile = mkOption {
      type = types.bool;
      default = true;
      description = "Point /nix/var/nix/profiles/default at nix and cachix, the Nix that jobs find first on PATH.";
    };

    unitPrefix = mkOption {
      type = types.strMatching "[a-z0-9-]+";
      default = "gh-job";
      description = "Prefix of the transient units and runner names. The broker must accept the same names.";
    };
    stateDir = mkOption {
      type = types.path;
      default = "/var/lib/gh-runner";
      description = "Base rootfs, slots, work folders and the shared cache.";
    };

    network = {
      prefix = mkOption {
        type = types.strMatching "[0-9]+\\.[0-9]+";
        default = "10.201";
        description = "First two octets of the /16 the per-job /30 networks are carved from. `<prefix>.0.1` is the host service address.";
      };
      nameservers = mkOption {
        type = types.listOf types.str;
        default = [
          "1.1.1.1"
          "8.8.8.8"
        ];
        description = "Resolvers written to the jobs' resolv.conf.";
      };
    };

    mirror = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Run a Docker Hub pull-through cache on the service address for the jobs' dockerd.";
      };
      port = mkOption {
        type = types.port;
        default = 5000;
      };
    };

    base = {
      nodeVersion = mkOption {
        type = types.str;
        default = "22";
      };
      goVersion = mkOption {
        type = types.str;
        default = "1.25.4";
      };
      extraSetup = mkOption {
        type = types.lines;
        default = "";
        example = "npm install -g --ignore-scripts some-tool@1.2.3";
        description = "Shell commands run as root in the new base rootfs. Changing them rebuilds the base.";
      };
      rebuildCalendar = mkOption {
        type = types.str;
        default = "Sun 04:00";
        description = "When the base rootfs is rebuilt to pick up Ubuntu updates.";
      };
    };

    broker = {
      region = mkOption { type = types.str; };
      url = mkOption {
        type = types.str;
        description = "Function URL of the broker (`broker_url` output of the Terraform module).";
      };
      queueUrl = mkOption { type = types.str; };
      trustAnchorArn = mkOption { type = types.str; };
      profileArn = mkOption { type = types.str; };
      roleArn = mkOption { type = types.str; };
      certificate = mkOption {
        type = types.str;
        default = "/etc/gh-runner/host.crt";
      };
      privateKey = mkOption {
        type = types.str;
        default = "/etc/gh-runner/host.tpm.key";
        description = "TSS2 key file of the TPM-resident host key. It is usable only with this host's TPM.";
      };
      signingHelper = mkOption {
        type = types.str;
        default = lib.getExe' pkgs.aws-signing-helper "aws_signing_helper";
        defaultText = lib.literalExpression ''lib.getExe' pkgs.aws-signing-helper "aws_signing_helper"'';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (s: s.shared || s.vcpu <= builtins.length cfg.cpus) (erlib.sizes cfg);
        message = "services.ephemeral-runner: a dedicated size needs more CPUs than `cpus` has.";
      }
      {
        assertion = cfg.memory.floorGiB >= 0 && cfg.memory.budgetGiB > 0;
        message = "services.ephemeral-runner: memory budget must be positive.";
      }
    ];

    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

    # Jobs run as `runner` (uid 1001) like GitHub-hosted runners; nix-daemon identifies clients by uid.
    users.groups.runner.gid = 1001;
    users.users.runner = {
      isSystemUser = true;
      uid = 1001;
      group = "runner";
    };

    environment.etc = {
      "ephemeral-runner/runner.conf".text = erlib.runnerConf cfg;
      "ephemeral-runner/cache.env".text = erlib.toEnvFile (erlib.cacheEnv cfg);
      "ephemeral-runner/config.json".source = configFile;
      "ephemeral-runner/base-extra.sh".text = cfg.base.extraSetup;
      "ephemeral-runner/resolv.conf".text =
        lib.concatMapStrings (ns: "nameserver ${ns}\n") cfg.network.nameservers + "options edns0 trust-ad\n";
    };

    environment.systemPackages = [ pkg ];

    systemd.tmpfiles.rules = [
      "d /etc/gh-runner 0755 root root -"
      "d ${cfg.stateDir} 0755 root root -"
      "d ${cfg.stateDir}/work 0755 root root -"
      "d /w 0755 root root -"
      "d /run/gh-runner 0700 root root -"
      "d /run/gh-runner-metrics 0755 root root -"
    ]
    ++ lib.optional cfg.jobNixProfile ''L+ /nix/var/nix/profiles/default - - - - ${jobNix}'';

    systemd.slices.ghrunner = {
      description = "Ephemeral GitHub runner jobs";
      sliceConfig = {
        MemoryHigh = "${toString slice.memoryHighGiB}G";
        MemoryMax = "${toString slice.memoryMaxGiB}G";
        MemorySwapMax = 0;
        IOWeight = cfg.io.weight;
      };
    };

    virtualisation.docker = lib.mkIf cfg.mirror.enable {
      enable = true;
      daemon.settings.log-driver = "local";
    };
    virtualisation.oci-containers = lib.mkIf cfg.mirror.enable {
      backend = "docker";
      containers.hub-mirror = {
        image = "public.ecr.aws/docker/library/registry:2";
        ports = [ "${net.serviceAddress}:${toString cfg.mirror.port}:5000" ];
        environment = {
          REGISTRY_PROXY_REMOTEURL = "https://registry-1.docker.io";
          REGISTRY_STORAGE_DELETE_ENABLED = "true";
        };
        volumes = [ "${cfg.stateDir}/hub-mirror:/var/lib/registry" ];
      };
    };

    systemd.services = {
      docker-hub-mirror = lib.mkIf cfg.mirror.enable {
        after = [ "gh-runner-netns.service" ];
        requires = [ "gh-runner-netns.service" ];
      };

      gh-runner-netns = {
        description = "Host side of the job networks (NAT, service address ${net.serviceAddress})";
        after = [
          "network-online.target"
          "firewall.service"
        ];
        wants = [ "network-online.target" ];
        before = [ "gh-runner-dispatcher.service" ];
        wantedBy = [ "multi-user.target" ];
        environment.GH_RUNNER_CONF = "/etc/ephemeral-runner/runner.conf";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkg}/bin/gh-runner-netns-up";
        };
      };

      gh-runner-host = {
        description = "Prepare host paths for runner slots";
        after = [ "local-fs.target" ];
        before = [ "gh-runner-dispatcher.service" ];
        wantedBy = [ "multi-user.target" ];
        path = tools;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # Work folders live at the short path /w/<id> (Unix sockets are limited to 107 bytes).
        script = ''
          mountpoint -q /w || mount --bind ${cfg.stateDir}/work /w
          # `container:` jobs mount the runner's externals from the same path on the host.
          if [ -e ${cfg.stateDir}/base-cli ] && ! mountpoint -q /opt/actions-runner; then
            mkdir -p /opt/actions-runner
            mount --bind -o ro "$(readlink -f ${cfg.stateDir}/base-cli)/opt/actions-runner" /opt/actions-runner
          fi
          systemctl list-units "${cfg.unitPrefix}-*" --no-legend | grep -q . && exit 0
          for d in ${cfg.stateDir}/slots/*; do
            [ -d "$d" ] || continue
            if mountpoint -q "$d/root"; then umount -l "$d/root"; fi
            rm -rf "$d"
          done
          rm -rf ${cfg.stateDir}/work/*
        '';
      };

      gh-runner-base = {
        description = "Build the runner base rootfs when its inputs change";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # Started by its timer: a build takes long, and neither a deployment nor the jobs that can use
        # the current base wait for it. Stopping it halfway would only waste the work.
        restartIfChanged = false;
        stopIfChanged = false;
        path = tools;
        environment = {
          GH_RUNNER_CONF = "/etc/ephemeral-runner/runner.conf";
          BASE_INPUTS = baseInputs;
        };
        serviceConfig = quiet // {
          Type = "oneshot";
          ExecStart = "${pkg}/bin/gh-runner-build-base";
          TimeoutStartSec = "2h";
        };
      };

      gh-runner-base-rebuild = {
        description = "Rebuild the runner base rootfs";
        restartIfChanged = false;
        path = tools;
        environment = {
          GH_RUNNER_CONF = "/etc/ephemeral-runner/runner.conf";
          BASE_INPUTS = baseInputs;
        };
        serviceConfig = quiet // {
          Type = "oneshot";
          ExecStart = "${pkg}/bin/gh-runner-build-base --force";
          TimeoutStartSec = "2h";
        };
      };

      gh-runner-dispatcher = {
        description = "Ephemeral GitHub runner dispatcher";
        after = [
          "network-online.target"
          "gh-runner-host.service"
          "gh-runner-netns.service"
        ];
        wants = [ "network-online.target" ];
        requires = [ "gh-runner-netns.service" ];
        wantedBy = [ "multi-user.target" ];
        path = tools;
        environment.GH_RUNNER_CONF = "/etc/ephemeral-runner/runner.conf";
        unitConfig.ConditionPathExists = cfg.broker.certificate;
        serviceConfig = {
          ExecStartPre = [
            "-${pkg}/bin/gh-runner-slot reap"
            "${pkg}/bin/gh-runner-accept"
          ];
          ExecStart = "${pkg}/bin/gh-runner-dispatcher run --config ${configFile}";
          TimeoutStartSec = "15min";
          Restart = "always";
          RestartSec = 5;
        };
      };
    };

    systemd.timers.gh-runner-base = {
      wantedBy = [ "timers.target" ];
      # A changed digest restarts the timer, which starts the build.
      unitConfig.X-BaseInputs = baseInputs;
      timerConfig = {
        OnActiveSec = "30s";
        OnUnitInactiveSec = "1h";
      };
    };
    systemd.timers.gh-runner-base-rebuild = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.base.rebuildCalendar;
        Persistent = true;
      };
    };
  };
}
