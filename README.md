# nix-ephemeral-runner

Ephemeral, per-job GitHub Actions self-hosted runners on one NixOS host. Each job gets a fresh
systemd-nspawn container with its own user namespace, network namespace and Docker daemon, built
on a read-only root from the Nix store. The container is destroyed when the job ends. No runner waits idle:
a runner is registered with a just-in-time (JIT) configuration only when a job is queued.

The host holds no GitHub credential. It authenticates to AWS with a key that never leaves its TPM,
and a small broker function registers each runner after checking the request against GitHub.

> Status: early. The host-side tools and the NixOS module work as described below; see
> [Roadmap](#roadmap) for what is not ported yet.

## Contents

- [Architecture](#architecture)
- [Design](#design)
- [Security model](#security-model)
- [Quick start](#quick-start)
- [Configuration](#configuration)
- [Repository layout](#repository-layout)
- [Development](#development)
- [Roadmap](#roadmap)

## Architecture

```mermaid
flowchart LR
  subgraph GitHub
    W[workflow_job webhook]
    API[REST API]
  end
  subgraph AWS
    EB[EventBridge bus] --> Q[SQS queue]
    SW[scheduled sweep] --> Q
    B[broker Lambda<br/>function URL, IAM auth]
    RA[IAM Roles Anywhere]
  end
  subgraph Host[NixOS host]
    TPM[(TPM key)]
    D[gh-runner-dispatcher]
    S[gh-runner-slot]
    J1[job container]
    J2[job container]
  end
  W --> EB
  TPM -- sign --> RA
  RA -- 1 h STS credentials --> D
  D -- ReceiveMessage --> Q
  D -- jit / release --> B
  B -- validate and register --> API
  D -- systemd-run --> S
  S --> J1 & J2
  J1 -. JIT runner .-> API
```

1. GitHub sends `workflow_job` events (`queued`, `in_progress`, `completed`) to an EventBridge bus.
   A rule forwards events whose single label belongs to the host to an SQS queue. A scheduled sweep
   re-enqueues jobs that are still queued after two minutes, which covers lost webhooks and host restarts.
2. `gh-runner-dispatcher` long-polls the queue, saves its state, and only then deletes the messages.
   Messages it cannot use are deleted too; it logs only their number (`messages_discarded`).
3. For a queued job it checks the capacity rules (CPU pool, memory budget, live `MemAvailable` and PSI),
   asks the broker for a JIT configuration, writes it to a root-only file, and starts a transient
   systemd unit with the size's CPU and memory limits and an IO weight.
4. The unit runs `gh-runner-slot`, which mounts an overlay on the job root, creates the job's veth
   pair, and starts `systemd-nspawn`. Inside, the entry point configures the network, starts dockerd,
   drops to the `runner` user (uid 1001, as on GitHub-hosted runners) and runs the JIT runner.
5. When the unit stops, `ExecStopPost` removes the overlay, the network and the work folder, and the
   dispatcher deletes the runner registration.

A JIT runner is bound to a label, not to a job: a runner started for job A may pick up job B of the
same repository and label. The dispatcher therefore drops a job from its queue only on `in_progress`,
`completed` or a 409 from the broker, and starts a runner only while queued jobs of a repository and
label outnumber its runners that have not picked up a job.

## Design

The implementation has three layers. Each piece goes in the lowest layer that can express it.

| Layer | What goes there | Selection rule |
| --- | --- | --- |
| Nix expressions (evaluation time) | The label table and each size's limits; the memory budget, floor, PSI ceilings and the slice limits derived from them; the network addresses; systemd units, slice and timers; `/etc/ephemeral-runner/{config.json,runner.conf,cache.env,resolv.conf}`; the job root (`nix/job-root.nix`); the TLC suite table; the VM test | Everything that is fixed once the configuration is known. Values are computed once, type-checked by the module system, and visible in `nix eval`. |
| Rust (runtime) | `gh-runner-dispatcher` (SQS, broker, admission, queue state, back-off), `gh-runner-cache-mount` (`open_tree` / `mount_setattr` / `move_mount`), `gh-runner-fast-entry` (socket activation of dockerd), `gh-runner-worktree` (Btrfs subvolume ioctls) | Long-running state, numeric decisions on live measurements, and syscall-level work where a shell would need to re-resolve paths or pass descriptors. These read the Nix-rendered config and embed no thresholds. |
| Shell via `writeShellApplication` (runtime) | `gh-runner-netns-up`, `gh-runner-jobnet`, `gh-runner-slot`, `gh-runner-cache-part` | One-shot wiring of existing tools (`ip`, `iptables`, `mount`, `systemd-nspawn`). Dependencies are pinned through `runtimeInputs`, and shellcheck runs at build time. |

Files that run inside the container (`runner/job-entry.sh`, `cache-select.sh`, `cache-ack.sh`,
`gui-entry.sh`, `slot-test.sh`) are plain scripts reached through `/nix` or bound read-only; they are
shellchecked by the package build. The broker's reference implementation is a Node.js Lambda with a
Terraform module.

Deployment is `nixos-rebuild switch`: a new flake revision changes the store paths in the units,
and the dispatcher restarts without stopping running jobs (they are separate units); it reads back its
queue and adopts those jobs. Before it starts, `gh-runner-accept` runs the acceptance test in a slot
started like a job, once per version. If that fails, the unit fails, which a deployment can use to
return to the previous generation. The job root is part of the system
closure, so a deployment replaces it and a rollback restores it. There is no image to build or refresh:
tools, including the Actions runner, are updated by updating nixpkgs. GitHub stops giving jobs to a runner
that is more than 30 days behind, so update nixpkgs at least every few weeks.

**Job root.** `nix/job-root.nix` is a directory of symlinks into the store at the usual paths (`/usr/bin`,
`/etc`, `/lib64`). `/nix` is bound read-only next to it. Unpatched binaries, such as those `setup-node`,
`setup-python` or Playwright install, start through [nix-ld](https://github.com/nix-community/nix-ld), which gives them the libraries listed there.

There is no `apt`. Get a missing tool with `nix shell nixpkgs#<tool>` or `job.extraPackages`. Also note:

- **Release binaries.** `gcc` links to the store's glibc, so a dynamically linked binary starts only where
  that store path exists. Build binaries for other machines with `cargo zigbuild`, a musl target or `CGO_ENABLED=0`.
- **Containers that mount system directories.** A command mounted from `/usr/bin` needs `/nix/store` in the
  container too. `/usr/bin/gh` is static and does not.
- **`container:` jobs.** JavaScript actions fail in them, because the runner's Node is linked to the store.

**Memory.** Admission uses the working set of the runner slice (`memory.current` without clean,
inactive page cache), not `memory.current`: jobs that have ended leave their page cache charged to the
slice, and counting it as use keeps an idle host from starting jobs. A job starts when the working set,
the growth still expected from units that are warming up, and its own growth fit below `MemoryHigh`.

Host memory PSI includes time spent reclaiming memory inside a job at its own limit. When host
`full avg10` reaches the ceiling, starts stop unless a unit has hit its own limit
(`memory.events.local` reports a positive `max`) and its current `memory.pressure` `some avg10` also
reaches the ceiling. In that case the dispatcher requires both host and slice readings and still
checks the projected `MemAvailable` floor, slice working set and reservation budget for every start.

Even with an empty queue, the dispatcher logs affected units as `memory_stall` at most every 30 seconds.
Compare `max_events` and `stall_total_us` (cumulative microseconds with at least one task stalled)
between records to see whether the unit keeps hitting its limit. Each record includes `unit`, `repo`,
`limit_bytes`, the assigned `job_id` (null until GitHub identifies it) and the original `launch_job_id`.

**CPU pressure.** The kernel leaves idle CPUs out of the host's `some avg10`, so one job with more threads
than its pinned CPUs or its quota raises it to nearly 100% while the other CPUs are idle. At or above
`pressure.cpuSomeAvg10Max` a job starts only if the job CPUs (`cpus`) had its vCPUs idle, measured from
`/proc/stat` over the last 5 to 30 seconds. The vCPUs of all jobs started since the beginning of that
measurement are subtracted first. Without a measurement, no job starts. The `waiting` log line has both values
(`cpu`, `idle_cpus`).

**IO pressure.** `avg10` stays above its ceiling for a while after a burst has ended. While it is at or
above `pressure.ioFullAvg10Max` and rises or stays level, no job starts. Once it has been falling for four
seconds, one job starts every four seconds, until it rises again (nothing starts) or drops below the
ceiling (no limit). The other capacity rules apply to these jobs too.

**Disk IO.** Weights decide who waits when the disk is busy; they do not cap a job on an idle disk.
`ghrunner.slice` has `IOWeight=50` (`io.weight`) against 100 for `system.slice` and the other top-level
slices, so host services go before jobs. Each job unit has `IOWeight=100`, so the jobs share the slice's
part equally and one job with many writes cannot take all of it.

The weights need all of the following; otherwise they are set but have no effect:

- cgroup v2 with the `io` controller. systemd enables it for the slice and the units.
- A disk that applies weights: either the `bfq` IO scheduler or iocost (`enable=1` for the device in
  `/sys/fs/cgroup/io.cost.qos`). `none`, `mq-deadline` and `kyber` ignore weights. NVMe disks usually
  run `none`. Check with `cat /sys/block/<disk>/queue/scheduler`; NixOS sets it with
  `hardware.block.scheduler`, for example `{ "nvme[0-9]*" = "bfq"; }`. The module does not change it, because
  `bfq` costs throughput on fast disks and the choice affects the whole host.
- A filesystem with cgroup writeback (Btrfs, ext4, XFS) under `<stateDir>`. On others, buffered writes are
  charged to the root cgroup. Btrfs metadata and journal writes can be charged there too.

Work that a job hands to a host service, such as a build in nix-daemon or a pull through the Docker Hub
mirror, is charged to that service. `io.max` is not used: its limits are per device and in absolute
numbers, and would also slow a job on an idle disk. The PSI check at admission still applies, and weights
do not by themselves lower the host's IO pressure: one job that saturates the disk can still delay new starts.

**Where jobs write.** These are all the places the slot's mounts let a job write to on disk (`runner/slot.sh`):

| Place | On the host | After the job | Can writes be reduced? |
| --- | --- | --- | --- |
| Root filesystem (`/home/runner`, `/opt/rustup`, ...) | `<stateDir>/slots/<unit>/upper`, overlay on the job root in the store | deleted | The job root is already shared. Tools that many jobs install can go into it with `job.extraPackages`. `CARGO_HOME` stays per job, because concurrent cleanups would delete each other's sources; its downloads are links into the cache. |
| Work folder `/w/<id>` | `<stateDir>/work/<id>` | deleted | Checkouts and build output belong to one job. The pnpm store used to be created here again by each job; it is now in the cache partition. |
| `/tmp` | `<stateDir>/slots/<unit>/tmp` | deleted | No content known to repeat. |
| `/var/lib/docker` | `<stateDir>/slots/<unit>/docker` | deleted | Jobs that use the same image unpack the same layers. Docker needs its data directory writable and for itself, so sharing it would weaken isolation. The mirror saves the download, not these writes. |
| Shared caches and `~/.cache` | `<stateDir>/cache/sealed/<owner>/<class>` | kept | Already shared within an owner and class. Sharing further would break the trust classes. |
| Nix store | `/nix`, written only by nix-daemon | kept | `/nix` is read-only in the job and a store path is written once for all jobs. |

The remaining writable mounts are the cache request folder (a few bytes) and tmpfs, which is memory.

pnpm ignores `PNPM_STORE_DIR`, so `cache.env` also sets the names it reads: `npm_config_store_dir` (up to
version 10) and `pnpm_config_store_dir` (since 11). `node_modules` is on another mount than the store, so
pnpm cannot hardlink into it. It clones the files where the filesystem can (Btrfs) and copies them elsewhere;
then a job still writes `node_modules`, but no longer downloads the packages.

When a job ends, its unit logs one line before the slot is deleted:

```json
{"event":"slot_usage","unit":"gh-job-cli-4c-0123abcd","used":{"rootfs":1048576,"work":2097152,"tmp":0,"docker":4096},"written":{"259:0":7340032}}
```

`used` is the allocated bytes left in each deleted place, and `written` the bytes the unit wrote per block
device (`io.stat`). A value that could not be read within five seconds is `null`. No file names are logged.
The dispatcher's `started` line has the same `unit` with the repository. To list the records:

```sh
journalctl -o cat -u 'gh-job-*' | grep '"slot_usage"'
```

What `written` has beyond the sum of `used` went to the cache partition or to files that were rewritten or
deleted during the job. It is an estimate: data deleted before it reached the disk is in `used` only, and
filesystem metadata may be charged elsewhere. The cache is not measured by itself, because it is large and
other jobs write to it at the same time. Nix builds and downloads are charged to nix-daemon, not to the job.

## Security model

**Host credential.** The only credential on the host is an ECDSA P-256 key generated inside the TPM
(`/etc/gh-runner/host.tpm.key` is a TSS2 blob usable only with that TPM). Its certificate is signed by a
throwaway CA whose key is destroyed after signing. IAM Roles Anywhere exchanges it for one-hour STS
credentials of a role that can only receive from the queue and call the broker's function URL.

**Broker.** The broker holds the GitHub App key (SSM). Before registering a runner it checks that the
repository is served (its owner, and optionally a [per-repository allow-list](broker/README.md#sharing-an-aws-account)), the job is queued right now, the job's single label is a host label, the runner name
matches that label, and, for old or retried jobs, that the workflow run attempt is still open. It can
read and delete only runners whose names it issued. A process that gains host root can use the key
while it runs there, but cannot copy it, and can do no more than register a runner for a job that is
already queued for a host label.

**Job isolation.** Root inside a job is not host root. This needs a kernel with ID-mapped mounts of
overlayfs: 7.3 has them, 6.18 does not (`boot.kernelPackages = pkgs.linuxPackages_latest`).

- `--private-users=pick` gives each job its own 65,536-uid range. Capabilities granted with
  `--capability=all` apply only in the job's user namespace, which also owns its network namespace,
  so the job's dockerd, mounts and iptables affect only the job.
- Host directories (work folder, cache partition, `/tmp`, `/var/lib/docker`) are bound with idmapped
  mounts; `/nix` is read-only and the job's uid is not a trusted user of nix-daemon.
- The JIT configuration is passed in a root-only file that the entry point reads and deletes; it never
  appears on a command line.
- Jobs reach the internet through NAT, and nothing on the host or on private networks except the
  Docker Hub mirror on the service address.
- No terminal is attached; interactive prompts fail instead of hanging.

**Cache partitions.** Shared caches (tool cache, npm, pnpm, Go, Cargo, Gradle, `~/.cache`, ...) are kept
per owner and per trust class under `<stateDir>/cache/sealed/<owner>/<class>/{data,home}`:

| Class | Jobs |
| --- | --- |
| `main` | push or schedule on the default branch |
| `pr` | pull requests from the same repository, `merge_group`, `workflow_dispatch`, other branches |
| `fork` | pull requests from forks |
| `event` | everything else (`issue_comment`, `workflow_run`, `pull_request_target`, tags, ...) |

The class is chosen by the runner's job-started hook from the job the runner actually received, before
any step runs, and the host accepts only the first request. The owner is the owner of the repository the
runner was registered for, which the job cannot change. The levels above `data` and `home` are root-only,
and `gh-runner-cache-mount` opens each source without following symlinks and checks that it resolves
under `sealed/` before binding the verified descriptor. A fork pull request therefore cannot write
what a default-branch build reads.

What remains is the kernel's user-namespace attack surface.

## Quick start

Requirements: an x86_64 NixOS host with a TPM 2.0, cgroup v2, and preferably Btrfs for `<stateDir>/work`;
an AWS account; a GitHub App with *Administration: read and write* and *Actions: read* on the repositories
it should serve, whose webhook delivers `workflow_job` events to an EventBridge bus.

1. **Create the host key** on the host, as root:

   ```sh
   nix shell nixpkgs#openssl nixpkgs#tpm2-openssl -c sh -c '
     export OPENSSL_MODULES=$(nix eval --raw nixpkgs#tpm2-openssl)/lib/ossl-modules
     openssl genpkey -provider tpm2 -algorithm EC -pkeyopt group:P-256 -out /etc/gh-runner/host.tpm.key
     openssl req -new -provider tpm2 -provider default -key /etc/gh-runner/host.tpm.key \
       -subj /CN=runner-host-1 -out host.csr'
   ```

   Sign it elsewhere with a throwaway CA, install `host.crt` as `/etc/gh-runner/host.crt`, and destroy the CA key:

   ```sh
   openssl req -x509 -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1830 \
     -subj /CN=runner-host-ca -addext basicConstraints=critical,CA:TRUE -keyout ca.key -out ca.pem
   openssl x509 -req -in host.csr -CA ca.pem -CAkey ca.key -days 1825 -sha256 \
     -extfile <(printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n') -out host.crt
   shred -u ca.key
   ```

2. **Deploy the broker** with the Terraform module. Pin `ref` to a [release tag](https://github.com/HikaruEgashira/nix-ephemeral-runner/tags) containing `broker/aws/terraform`.

   ```hcl
   module "runners" {
     source            = "github.com/HikaruEgashira/nix-ephemeral-runner//broker/aws/terraform?ref=v0.2.1"
     event_bus_name    = "github-webhooks"
     owners            = ["my-org"]
     labels            = ["self-2vcpu-ubuntu-2404", "self-4vcpu-ubuntu-2404", "self-8vcpu-ubuntu-2404"]
     app_id_parameter  = { name = aws_ssm_parameter.app_id.name, arn = aws_ssm_parameter.app_id.arn }
     app_key_parameter = { name = aws_ssm_parameter.app_key.name, arn = aws_ssm_parameter.app_key.arn }
     host_ca_pem       = file("ca.pem")
     host_cn           = "runner-host-1"
   }
   output "broker" { value = module.runners.broker }
   ```

3. **Enable the module** on the host:

   ```nix
   {
     inputs.nix-ephemeral-runner.url = "github:HikaruEgashira/nix-ephemeral-runner";
     outputs = { nixpkgs, nix-ephemeral-runner, ... }: {
       nixosConfigurations.runner-host-1 = nixpkgs.lib.nixosSystem {
         system = "x86_64-linux";
         modules = [
           ./configuration.nix
           nix-ephemeral-runner.nixosModules.default
           ({ lib, ... }: {
             services.ephemeral-runner = {
               enable = true;
               owners = [ "my-org" ];
               sizes = [ 2 4 8 ];
               cpus = lib.range 0 15;
               memory.budgetGiB = 24;
               broker = {
                 region = "us-east-1";
                 url = "https://<id>.lambda-url.us-east-1.on.aws/";
                 queueUrl = "https://sqs.us-east-1.amazonaws.com/<account>/ephemeral-runners-queued";
                 trustAnchorArn = "arn:aws:rolesanywhere:...";
                 profileArn = "arn:aws:rolesanywhere:...";
                 roleArn = "arn:aws:iam::<account>:role/ephemeral-runners-host";
               };
             };
           })
         ];
       };
     };
   }
   ```

   `nixos-rebuild switch` runs the acceptance test and starts the dispatcher.

4. **Use a label** in a workflow. Each job names exactly one label:

   ```yaml
   jobs:
     test:
       runs-on: self-4vcpu-ubuntu-2404
   ```

## Configuration

All options are under `services.ephemeral-runner`. Run `nix eval .#legacyPackages.x86_64-linux.exampleConfig`
to see the dispatcher configuration a host renders.

| Option | Default | Meaning |
| --- | --- | --- |
| `owners` | (required) | Repository owners served. Must match the broker's `owners`. |
| `labelPrefix`, `labelOs` | `"self-"`, `"ubuntu-2404"` | Labels are `<prefix><N>vcpu-<os>[-gui\|-agent]`. |
| `sizes` | `[2 4 8 16]` | vCPU counts of CLI labels. |
| `memPerVcpuGiB` | `2` | `MemoryMax` per vCPU of dedicated sizes. |
| `reservePerVcpuGiB` | `1` | Budget reserved per vCPU of a dedicated size (typical use, not the limit). |
| `growthPerVcpuGiB` | `memPerVcpuGiB` | Memory per vCPU a dedicated job is expected to reach while it warms up. |
| `shared.enable` | `true` | 2-vCPU CLI jobs share CPUs (`CPUQuota=200%`) instead of taking dedicated ones. |
| `shared.{reserveGiB,max,warmupSec,cpuWeight}` | `1`, `32`, `20`, `50` | Shared 2-vCPU reservation, concurrency, warm-up and weight. |
| `agent.sizes` | `[]` | `-agent` labels: shared CPU with low weight, for jobs that mostly wait on remote services. |
| `agent.{memMaxGiB,reserveGiB,growthGiB,max,cpuWeight}` | `6`, `2`, `memMaxGiB`, `20`, `20` | Agent limits. |
| `gui.{enable,sizes,max}` | `false`, `[4]`, `1` | `-gui` labels with Xvfb, Chromium, a JDK and noVNC on host `localhost:6080`. |
| `cpus` | (required) | CPU numbers runners may use. Dedicated sizes take distinct CPUs. |
| `memory.budgetGiB` | (required) | Sum of reservations; also the slice's `MemoryMax`. |
| `memory.floorGiB` | `12` | `MemAvailable` that must remain after starting units' increments and the new one. |
| `memory.warmupSec` | `180` | Seconds a new dedicated or agent unit counts as its full expected growth. |
| `memory.highMarginGiB` | `4` | The slice's `MemoryHigh` is the budget minus this. |
| `io.weight` | `50` | `IOWeight` of the slice that holds all jobs; other slices have 100. Needs `bfq` or iocost on the disk (see [Design](#design)). |
| `pressure.{cpuSomeAvg10Max,memoryFullAvg10Max,ioFullAvg10Max}` | `50`, `1`, `5` | Host PSI `avg10` (%) ceilings. Idle CPUs, unit-local memory stalls with room on the host and falling IO pressure have exceptions described in Design. |
| `jitParallelism` | `4` | Bounds the JIT requests per scheduling round (four times this value). |
| `headWaitSec` | `60` | Seconds after which a waiting job goes before newer ones and, if it lacks room, keeps smaller jobs from taking it (for 2 of every 3 minutes). |
| `metrics.repos` | `[]` | Repositories whose 2-vCPU jobs see five-minute admission metrics read-only at `/run/gh-runner-metrics/2vcpu.json`. |
| `metrics.revision` | commit of this flake | Commit recorded as `revision` in each sample; `null` when the flake's tree is dirty. A new commit restarts the dispatcher where metrics are on. |
| `repoCpuShare` | `1.0` | Share of the CPU pool one non-priority repository may hold while others wait. |
| `priorityRepos` | `[]` | Repository globs scheduled first and exempt from `repoCpuShare`. |
| `branchCaps` | `[]` | Fixed concurrency caps (`repos`, `branchPrefix`, `max`) for branch prefixes in given repositories, also on an idle host. |
| `branchShares` | `[]` | Branch groups (`repos`, `branchPrefix`, `cpuShare`; for example bot branches) that hold at most that share of `cpus` while a job outside the group waits, and are not limited otherwise. All sizes count with their label's vCPUs, also in `priorityRepos`. A group that holds nothing may start one larger job. |
| `unitPrefix` | `"gh-job"` | Prefix of unit and runner names. Must match the broker's `unit_prefix`. |
| `stateDir` | `/var/lib/gh-runner` | Slots, work folders and the cache. |
| `network.prefix` | `"10.201"` | The /16 for per-job /30 networks; `<prefix>.0.1` is the service address. |
| `network.nameservers` | `["1.1.1.1" "8.8.8.8"]` | Resolvers inside jobs. |
| `mirror.{enable,port}` | `true`, `5000` | Docker Hub pull-through cache for the jobs' dockerd. |
| `job.extraPackages` | `[]` | Packages whose commands jobs find in `/usr/bin`, in addition to `nix/job-root.nix`. |
| `job.extraLibraries` | `[]` | Libraries for unpatched binaries (nix-ld), in addition to `nix/job-root.nix`. |
| `broker.*` | | Outputs of the Terraform module, plus the certificate and TPM key paths. |
| `jobNixProfile` | `true` | Point `/nix/var/nix/profiles/default` at nix and cachix, which jobs find first on `PATH`. |

What a job sees: a NixOS userland (x86_64) at the usual paths; user `runner` (uid 1001) with passwordless sudo and the `docker`
and `kvm` groups; Docker with compose and buildx; Nix through the host daemon (actions that install Nix
detect it and skip); `/dev/kvm` when present; `nproc` equal to the label's vCPU count for dedicated sizes;
the work folder at `/w/<id>` (short enough for Unix socket paths).

## Repository layout

| Path | Contents |
| --- | --- |
| `flake.nix` | `nixosModules.default`, `packages`, `checks`, `lib` |
| `nix/lib.nix` | Evaluation-time logic: label table, derived limits, rendered configuration |
| `nix/module.nix` | NixOS module (options, units, slice, timers, files) |
| `nix/package.nix` | Rust binaries, `writeShellApplication` tools and in-job files |
| `nix/tests/` | Example host, configuration fixture, lib checks, NixOS VM test |
| `crates/` | Rust workspace: `core` (types), `dispatcher`, `cache-mount`, `fast-entry`, `worktree` |
| `runner/` | Shell sources of the host tools and the in-job scripts |
| `broker/` | Broker interface ([broker/README.md](broker/README.md)) and the AWS reference implementation |
| `formal/` | TLA+ models of the dispatcher, checked with TLC ([formal/README.md](formal/README.md)) |

## Development

```sh
nix develop                      # cargo, clippy, rustfmt, shellcheck, node, opentofu
cargo test --workspace
node --test broker/aws/lambda/index.spec.mjs
(cd broker/aws/terraform && tofu init -backend=false && tofu test)
nix build .#legacyPackages.x86_64-linux.acceptance.driver && ./result/bin/nixos-test-driver  # real slots (KVM, internet)
nix flake check -L               # package (shellcheck), lib checks, fixture, VM test (x86_64-linux, KVM)
nix build .#formal-check         # TLC on every model configuration
```

After changing `nix/lib.nix` or `nix/tests/example.nix`, regenerate the fixture the Rust tests read:

```sh
nix eval --json .#legacyPackages.x86_64-linux.exampleConfig | jq -S . > nix/tests/config.json
```

Releases are cut by pushing a tag `v<version>` that matches `Cargo.toml`; the release workflow runs the
checks and attaches the x86_64-linux binaries.

## Roadmap

The dispatcher started as a Python program; the following parts are not ported to the Rust dispatcher
yet. Each has an issue in this repository.

- Adaptive shared capacity: raising the shared 2-vCPU limit in steps under low PSI and lowering it under
  pressure.
- Mapping the TLA+ models to the Rust implementation (they describe the original dispatcher).
- A probe that `open_by_handle_at` is unusable inside a job (was a Python check in `slot-test.sh`).
