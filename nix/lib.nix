# Evaluation-time logic: everything that is fixed once the configuration is known.
# The runtime tools (Rust and shell) read the values rendered here and embed none of them.
{ lib }:
rec {
  # `self-4vcpu-ubuntu-2404`, `self-4vcpu-ubuntu-2404-gui`, `self-2vcpu-ubuntu-2404-agent`
  mkLabel =
    {
      prefix,
      os,
      vcpu,
      kind,
    }:
    "${prefix}${toString vcpu}vcpu-${os}${lib.optionalString (kind != "cli") "-${kind}"}";

  # The label table: one row per label with its unit limits and what it reserves from the budget.
  sizes =
    cfg:
    let
      label = vcpu: kind: mkLabel {
        prefix = cfg.labelPrefix;
        os = cfg.labelOs;
        inherit vcpu kind;
      };
      cli = map (
        vcpu:
        let
          shared = cfg.shared.enable && vcpu == 2;
        in
        {
          label = label vcpu "cli";
          kind = "cli";
          inherit vcpu shared;
          memMaxGiB = vcpu * cfg.memPerVcpuGiB;
          reserveGiB = if shared then cfg.shared.reserveGiB else vcpu * cfg.reservePerVcpuGiB;
          growthGiB = if shared then cfg.shared.reserveGiB else vcpu * cfg.growthPerVcpuGiB;
          cpuQuotaPercent = if shared then vcpu * 100 else null;
          cpuWeight = if shared then cfg.shared.cpuWeight else null;
        }
      ) cfg.sizes;
      gui = map (vcpu: {
        label = label vcpu "gui";
        kind = "gui";
        inherit vcpu;
        shared = false;
        memMaxGiB = vcpu * cfg.memPerVcpuGiB;
        reserveGiB = vcpu * cfg.reservePerVcpuGiB;
        growthGiB = vcpu * cfg.growthPerVcpuGiB;
        cpuQuotaPercent = null;
        cpuWeight = null;
      }) (lib.optionals cfg.gui.enable cfg.gui.sizes);
      agent = map (vcpu: {
        label = label vcpu "agent";
        kind = "agent";
        inherit vcpu;
        shared = true;
        memMaxGiB = cfg.agent.memMaxGiB;
        reserveGiB = cfg.agent.reserveGiB;
        growthGiB = cfg.agent.growthGiB;
        cpuQuotaPercent = vcpu * 100;
        cpuWeight = cfg.agent.cpuWeight;
      }) cfg.agent.sizes;
    in
    cli ++ gui ++ agent;

  labels = cfg: map (s: s.label) (sizes cfg);

  # Derived slice limits: the budget is the hard ceiling, reclaim starts a little below it.
  slice = cfg: {
    memoryHighGiB = lib.max 1 (cfg.memory.budgetGiB - cfg.memory.highMarginGiB);
    memoryMaxGiB = cfg.memory.budgetGiB;
  };

  # The host-side service address and the /16 the job networks are carved from.
  network = cfg: {
    cidr = "${cfg.network.prefix}.0.0/16";
    serviceAddress = "${cfg.network.prefix}.0.1";
  };

  # Shared-cache environment injected into every job. Paths are the same on the host and in the job.
  cacheEnv =
    cfg:
    let
      c = "${cfg.stateDir}/cache";
    in
    {
      RUNNER_TOOL_CACHE = "${c}/toolcache";
      AGENT_TOOLSDIRECTORY = "${c}/toolcache";
      npm_config_cache = "${c}/npm";
      YARN_CACHE_FOLDER = "${c}/yarn";
      PNPM_STORE_DIR = "${c}/pnpm-store";
      # pnpm itself ignores PNPM_STORE_DIR and would fill a new store in each job's work folder. It reads
      # its settings from npm_config_* up to version 10 and from pnpm_config_* since 11.
      npm_config_store_dir = "${c}/pnpm-store";
      pnpm_config_store_dir = "${c}/pnpm-store";
      BUN_INSTALL_CACHE_DIR = "${c}/bun";
      PIP_CACHE_DIR = "${c}/pip";
      UV_CACHE_DIR = "${c}/uv";
      GOMODCACHE = "${c}/go/mod";
      GOCACHE = "${c}/go/build";
      # Per job: concurrent jobs' cache cleanups must not delete each other's registry/src.
      CARGO_HOME = "/home/runner/.cargo";
      GRADLE_USER_HOME = "${c}/gradle";
      ANDROID_HOME = "${c}/android-sdk";
      ANDROID_SDK_ROOT = "${c}/android-sdk";
      ANDROID_USER_HOME = "${c}/android-user";
      TF_PLUGIN_CACHE_DIR = "${c}/terraform-providers";
    };

  # KEY=VALUE text for the shell tools (sourced, so values are quoted).
  toEnvFile =
    attrs: lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${lib.escapeShellArg (toString v)}\n") attrs);

  # The shell layer's settings: paths and addresses only, no thresholds.
  runnerConf =
    {
      cfg,
      jobRoot,
      jobRootGui,
      sudo,
    }:
    toEnvFile {
      ROOT = cfg.stateDir;
      CACHE_DIR = "${cfg.stateDir}/cache";
      UNIT_PREFIX = cfg.unitPrefix;
      JOB_NET_PREFIX = cfg.network.prefix;
      SERVICE_ADDR = (network cfg).serviceAddress;
      MIRROR_PORT = cfg.mirror.port;
      JOB_ROOT = jobRoot;
      SUDO = sudo;
    }
    + lib.optionalString cfg.gui.enable (toEnvFile {
      JOB_ROOT_GUI = jobRootGui;
    });

  # The dispatcher's configuration (read by crates/core `Config`).
  dispatcherConfig =
    {
      cfg,
      slot,
    }:
    {
      sizes = sizes cfg;
      inherit (cfg) cpus owners priorityRepos;
      memory = {
        inherit (cfg.memory) budgetGiB floorGiB warmupSec;
        sharedWarmupSec = cfg.shared.warmupSec;
        highGiB = (slice cfg).memoryHighGiB;
      };
      pressure = cfg.pressure;
      limits = {
        guiMax = cfg.gui.max;
        agentMax = cfg.agent.max;
        sharedMax = cfg.shared.max;
        inherit (cfg) jitParallelism repoCpuShare headWaitSec;
      };
      inherit (cfg) branchCaps branchShares;
      metrics =
        if cfg.metrics.repos == [ ] then
          null
        else
          {
            label = mkLabel {
              prefix = cfg.labelPrefix;
              os = cfg.labelOs;
              vcpu = 2;
              kind = "cli";
            };
            inherit (cfg.metrics) repos revision;
          };
      slice = "ghrunner.slice";
      unitPrefix = cfg.unitPrefix;
      broker = {
        inherit (cfg.broker)
          region
          url
          queueUrl
          certificate
          privateKey
          trustAnchorArn
          profileArn
          roleArn
          ;
        signingHelper = cfg.broker.signingHelper;
      };
      paths = {
        stateDir = cfg.stateDir;
        runDir = "/run/gh-runner";
        inherit slot;
      };
    };
}
