//! gh-runner-dispatcher
//!
//!   gh-runner-dispatcher run --config <config.json>
//!   gh-runner-dispatcher check-config <config.json>
//!   gh-runner-dispatcher plan --config <config.json> --state <queue.json>
//!   gh-runner-dispatcher slot-test --config <config.json> --script <slot-test.sh> --base <base-cli> [--kind gui]
//!
//! `plan` prints what `run` would start now from a saved queue and the live
//! host sample, without calling AWS (used by the NixOS VM test). `slot-test`
//! starts a slot exactly like a job, but runs the acceptance test in it.

use gh_runner_core::{parse_unit_name, protocol, Action, Config, JobEvent, Kind};
use gh_runner_dispatcher::aws::{self, now_secs, parse_rfc3339, Aws};
use gh_runner_dispatcher::metrics::{block, Metrics, Observation, Start};
use gh_runner_dispatcher::pool::{self, IdleMeter, Sample};
use gh_runner_dispatcher::select::{select, Head, IoPace, Pick};
use gh_runner_dispatcher::state::{key, Runner, State};
use gh_runner_dispatcher::{live_units, parse_cpus, unit_command};
use std::collections::{BTreeMap, BTreeSet};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// A runner nothing picked up is stopped after this many seconds.
const IDLE_TIMEOUT: u64 = 600;
const RUNNER_POLL: u64 = 30;
/// A queued job without events is checked with the broker this often.
const STALE_CHECK: u64 = 300;
/// A job behind `needs` is announced before the API reports it queued: retry a 409 this long.
const NOT_QUEUED_GRACE: u64 = 180;
/// Scheduling returns to the queue after this long, however many jobs wait.
const ROUND: Duration = Duration::from_secs(10);
const SQS_BATCH: usize = 10;
const METRICS_FILE: &str = "/run/gh-runner-metrics/2vcpu.json";

fn log(event: &str, fields: serde_json::Value) {
    let mut line = serde_json::json!({ "event": event });
    if let (Some(line), Some(fields)) = (line.as_object_mut(), fields.as_object()) {
        line.extend(fields.clone());
    }
    println!("{line}");
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

fn load_config(path: &str) -> Result<Config, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    Config::from_json(&text)
}

fn arg(args: &[String], name: &str) -> Option<String> {
    args.iter()
        .position(|a| a == name)
        .and_then(|i| args.get(i + 1))
        .cloned()
}

fn random_id() -> u32 {
    let mut bytes = [0u8; 4];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        use std::io::Read;
        let _ = f.read_exact(&mut bytes);
    }
    u32::from_le_bytes(bytes)
}

fn write_secret(path: &Path, content: &str) -> std::io::Result<()> {
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(content.as_bytes())
}

fn env_line(k: &str, v: &str) -> bool {
    !k.is_empty()
        && k.bytes()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
        && !k.as_bytes()[0].is_ascii_digit()
        && !v.contains('\n')
}

/// Runs `work` for every item at once and returns the results in order.
fn parallel<T: Sync, R: Send>(items: &[T], work: impl Fn(&T) -> R + Sync) -> Vec<R> {
    std::thread::scope(|scope| {
        let threads: Vec<_> = items.iter().map(|i| scope.spawn(|| work(i))).collect();
        threads
            .into_iter()
            .map(|t| t.join().expect("worker panicked"))
            .collect()
    })
}

fn save_state(state: &State, path: &Path) -> Result<(), String> {
    state
        .save(path)
        .map_err(|e| format!("save {}: {e}", path.display()))
}

/// Applies a batch, saves the queue, and only then acknowledges the messages. When the save fails
/// nothing is acknowledged, so SQS delivers the batch again.
fn settle(
    state: &mut State,
    config: &Config,
    path: &Path,
    batch: aws::Batch,
    now: u64,
    acknowledge: impl FnOnce(Vec<serde_json::Value>) -> aws::Result<usize>,
) -> Result<(), String> {
    for event in &batch.events {
        state.apply(config, event, now);
    }
    save_state(state, path)?;
    if batch.discarded > 0 {
        // Only the count: the body is untrusted.
        log(
            "messages_discarded",
            serde_json::json!({ "count": batch.discarded }),
        );
    }
    match acknowledge(batch.entries) {
        Ok(0) => {}
        Ok(failed) => log("ack_partial", serde_json::json!({ "failed": failed })),
        Err(e) => log("ack_failed", serde_json::json!({ "error": e.to_string() })),
    }
    Ok(())
}

struct Dispatcher {
    config: Config,
    aws: Aws,
    state: State,
    state_path: PathBuf,
    head: Option<Head>,
    io: IoPace,
    metrics: Option<Metrics>,
    blocks: BTreeSet<&'static str>,
    /// Why each job waited in the last selection, by `key`.
    reasons: BTreeMap<String, &'static str>,
    sample: Sample,
    idle: IdleMeter,
    checked: u64,
    reported: u64,
    stalls_reported: u64,
}

impl Dispatcher {
    fn save(&self) -> Result<(), String> {
        save_state(&self.state, &self.state_path)
    }

    fn live(&self) -> Option<BTreeSet<String>> {
        let out = Command::new("systemctl")
            .args([
                "list-units",
                "--all",
                "--plain",
                "--no-legend",
                "--type=service",
            ])
            .arg(format!("{}-*", self.config.unit_prefix))
            .output()
            .ok()?;
        out.status.success().then(|| {
            live_units(&String::from_utf8_lossy(&out.stdout))
                .into_iter()
                .collect()
        })
    }

    /// Takes over the jobs a previous dispatcher started: their CPUs and memory stay reserved. A
    /// unit without a record counts as busy until it ends.
    fn adopt(&mut self) -> Result<(), String> {
        let live = self.live().ok_or("cannot list the running jobs")?;
        self.state.runners.retain(|unit, _| live.contains(unit));
        let now = now_secs();
        for unit in live {
            let Some((kind, _, _)) = parse_unit_name(&self.config.unit_prefix, &unit) else {
                continue;
            };
            let out = Command::new("systemctl")
                .args(["show", &unit, "-p", "AllowedCPUs", "--value"])
                .output()
                .map_err(|e| e.to_string())?;
            let cpus = parse_cpus(String::from_utf8_lossy(&out.stdout).trim());
            let runner = self
                .state
                .runners
                .entry(unit.clone())
                .or_insert_with(|| Runner {
                    unit: unit.clone(),
                    repo: String::new(),
                    label: String::new(),
                    branch: String::new(),
                    kind,
                    runner_id: 0,
                    started: now,
                    cpus: Vec::new(),
                    busy: true,
                    job_id: 0,
                    assigned_job_id: None,
                    polled: now,
                });
            runner.cpus = cpus;
            log(
                "adopted",
                serde_json::json!({ "unit": unit, "repo": runner.repo, "busy": runner.busy }),
            );
        }
        Ok(())
    }

    fn release(&self, runner: &Runner) {
        if runner.runner_id == 0 {
            return;
        }
        let request = protocol::Request::Release {
            repo: &runner.repo,
            runner_id: runner.runner_id,
        };
        match self.aws.call::<serde_json::Value>(&request) {
            Ok(_) | Err(aws::Error::Status(400..=499, _)) => {}
            Err(e) => log(
                "release_failed",
                serde_json::json!({ "unit": runner.unit, "error": e.to_string() }),
            ),
        }
    }

    /// Forgets runners whose unit has ended. GitHub removes the registration of an ephemeral runner
    /// that took a job; one that ended without is deleted here.
    fn reap(&mut self) {
        let Some(live) = self.live() else {
            return;
        };
        let gone: Vec<Runner> = self
            .state
            .runners
            .values()
            .filter(|r| !live.contains(&r.unit))
            .cloned()
            .collect();
        for runner in &gone {
            self.state.runners.remove(&runner.unit);
        }
        let unused: Vec<Runner> = gone.into_iter().filter(|r| !r.busy).collect();
        parallel(&unused, |r| self.release(r));
    }

    /// Asks the broker about runners that have not picked up a job, and stops those nobody uses.
    fn poll_idle(&mut self) {
        let now = now_secs();
        let due: Vec<Runner> = self
            .state
            .runners
            .values()
            .filter(|r| !r.busy && now.saturating_sub(r.polled) >= RUNNER_POLL)
            .cloned()
            .collect();
        let states = parallel(&due, |r| {
            if r.runner_id == 0 {
                return Some(false);
            }
            let request = protocol::Request::Runner {
                repo: &r.repo,
                runner_id: r.runner_id,
            };
            let reply = self.aws.call::<protocol::RunnerStatus>(&request);
            reply.ok().map(|s| s.busy)
        });
        for (runner, busy) in due.iter().zip(states) {
            let Some(entry) = self.state.runners.get_mut(&runner.unit) else {
                continue;
            };
            entry.polled = now;
            entry.busy = busy.unwrap_or(false);
            if busy != Some(false) || now.saturating_sub(runner.started) <= IDLE_TIMEOUT {
                continue;
            }
            log("idle_timeout", serde_json::json!({ "unit": runner.unit }));
            // The reservation stays until systemd reports the unit gone.
            let _ = Command::new("systemctl")
                .args(["stop", "--no-block", &runner.unit])
                .status();
        }
    }

    /// Drops queued jobs whose events were lost: only the broker can tell that they have ended.
    fn drop_stale(&mut self) {
        let now = now_secs();
        if now.saturating_sub(self.checked) < 60 {
            return;
        }
        self.checked = now;
        let mut by_repo: BTreeMap<String, Vec<u64>> = BTreeMap::new();
        for p in self.state.pending.values() {
            if now.saturating_sub(p.checked.max(p.first_seen)) > STALE_CHECK {
                by_repo.entry(p.repo.clone()).or_default().push(p.job_id);
            }
        }
        for (repo, ids) in by_repo {
            for job_ids in ids.chunks(50) {
                let request = protocol::Request::Jobs {
                    repo: &repo,
                    job_ids,
                };
                let jobs = match self.aws.call::<protocol::Jobs>(&request) {
                    Ok(reply) => reply.jobs,
                    Err(e) => {
                        log(
                            "jobs_failed",
                            serde_json::json!({ "repo": repo, "error": e.to_string() }),
                        );
                        continue;
                    }
                };
                for id in job_ids {
                    let k = key(&repo, *id);
                    match jobs.get(&id.to_string()).map(String::as_str) {
                        Some("in_progress" | "completed" | "gone") => {
                            self.state.pending.remove(&k);
                            self.state.finished.insert(k, now);
                        }
                        Some("queued") => {
                            if let Some(p) = self.state.pending.get_mut(&k) {
                                p.checked = now;
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
    }

    fn refuse(&mut self, pick: &Pick, error: &aws::Error) {
        let k = key(&pick.job.repo, pick.job.job_id);
        let now = now_secs();
        let young = now.saturating_sub(pick.job.first_seen) < NOT_QUEUED_GRACE;
        let status = match error {
            aws::Error::Status(code, _) => Some(*code),
            aws::Error::Other(_) => None,
        };
        let early = young && status == Some(409) && error.to_string().contains("is not queued");
        if early {
            if let Some(p) = self.state.pending.get_mut(&k) {
                p.not_before = now + 10;
            }
        } else if matches!(status, Some(400 | 403 | 409)) {
            self.state.pending.remove(&k);
            self.state.finished.insert(k.clone(), now);
        } else {
            self.state.defer(&k, now);
        }
        log(
            "jit_refused",
            serde_json::json!({ "job": k, "retry": self.state.pending.contains_key(&k), "error": error.to_string() }),
        );
    }

    fn launch(&self, pick: &Pick, jit: &protocol::Jit, path: &str) -> Result<(), String> {
        let runner = &pick.runner;
        let size = self
            .config
            .size(&runner.label)
            .ok_or("label is not configured")?;
        let mut env = jit.env.clone();
        env.insert(
            "ACTIONS_RUNNER_INPUT_JITCONFIG".into(),
            jit.encoded_jit_config.clone(),
        );
        let content: String = env
            .iter()
            .filter(|(k, v)| env_line(k, v))
            .map(|(k, v)| format!("{k}={v}\n"))
            .collect();
        let secret = Path::new(&self.config.paths.run_dir).join(format!("{}.env", runner.unit));
        write_secret(&secret, &content).map_err(|e| e.to_string())?;
        let cmd = unit_command(
            &self.config,
            size,
            &runner.unit,
            &runner.cpus,
            &runner.repo,
            path,
        );
        let status = Command::new(&cmd[0]).args(&cmd[1..]).status();
        match status {
            Ok(status) if status.success() => Ok(()),
            other => {
                let _ = std::fs::remove_file(&secret);
                Err(format!("systemd-run: {other:?}"))
            }
        }
    }

    /// Starts runners in batches of `jit_parallelism` until nothing more fits. Returns whether jobs
    /// that might fit are left for the next round.
    fn schedule(&mut self) -> Result<bool, String> {
        let path = std::env::var("PATH").unwrap_or_default();
        let parallelism = self.config.limits.jit_parallelism.max(1) as usize;
        let base = Path::new(&self.config.paths.state_dir).join("base-cli");
        let mut tried = BTreeSet::new();
        let begin = Instant::now();
        loop {
            self.blocks.clear();
            self.reasons.clear();
            self.sample = Sample::read(
                &self.config,
                &self.state.runners,
                &mut self.idle,
                now_secs(),
            );
            if !base.exists() {
                return Ok(false); // The first base is still being built.
            }
            let now = now_secs();
            self.report_memory_stalls(now);
            let out = select(
                &self.config,
                &self.state,
                &self.sample,
                &mut self.head,
                &mut self.io,
                &tried,
                parallelism,
                now,
                random_id,
            );
            self.blocks
                .extend(out.refused.iter().map(|(_, r)| block(r)));
            if out.held > 0 {
                self.blocks.insert("blockHeadMs");
            }
            self.report(&out.refused, out.held, now);
            self.reasons = out.reasons;
            if out.picks.is_empty() {
                return Ok(false);
            }
            for pick in &out.picks {
                tried.insert(key(&pick.job.repo, pick.job.job_id));
                let unit = pick.runner.unit.clone();
                self.state.runners.insert(unit, pick.runner.clone());
            }
            let clock = Instant::now();
            let replies = parallel(&out.picks, |pick| {
                self.aws.call::<protocol::Jit>(&protocol::Request::Jit {
                    repo: &pick.job.repo,
                    job_id: pick.job.job_id,
                    label: &pick.job.label,
                    name: &pick.runner.unit,
                    retry: pick.job.attempts > 0,
                })
            });
            let jit_ms = clock.elapsed().as_millis() as u64;
            let mut ready = Vec::new();
            for (pick, reply) in out.picks.into_iter().zip(replies) {
                match reply {
                    Ok(jit) => {
                        if let Some(r) = self.state.runners.get_mut(&pick.runner.unit) {
                            r.runner_id = jit.runner_id;
                        }
                        self.state
                            .launched(&key(&pick.job.repo, pick.job.job_id), now_secs());
                        ready.push((pick, jit));
                    }
                    Err(e) => {
                        self.state.runners.remove(&pick.runner.unit);
                        self.refuse(&pick, &e);
                    }
                }
            }
            // The registrations exist from here on: record them before the units start.
            self.save()?;
            let results = parallel(&ready, |(pick, jit)| self.launch(pick, jit, &path));
            for ((pick, _), result) in ready.iter().zip(results) {
                let unit = &pick.runner.unit;
                match result {
                    Ok(()) => log(
                        "started",
                        serde_json::json!({ "unit": unit, "repo": pick.job.repo, "job_id": pick.job.job_id, "label": pick.job.label,
                            "cpus": pick.runner.cpus, "waited": now_secs().saturating_sub(pick.job.first_seen), "jit_ms": jit_ms }),
                    ),
                    Err(e) => {
                        let k = key(&pick.job.repo, pick.job.job_id);
                        self.state.defer(&k, now_secs());
                        // `reap` frees the reservation and the registration once no unit is left.
                        log(
                            "start_failed",
                            serde_json::json!({ "unit": unit, "error": e }),
                        );
                    }
                }
            }
            if begin.elapsed() >= ROUND || tried.len() >= 4 * parallelism {
                return Ok(true);
            }
        }
    }

    fn report_memory_stalls(&mut self, now: u64) {
        if self.sample.memory_stalls.is_empty() || now.saturating_sub(self.stalls_reported) < 30 {
            return;
        }
        self.stalls_reported = now;
        for (unit, stall) in &self.sample.memory_stalls {
            let runner = &self.state.runners[unit];
            log(
                "memory_stall",
                serde_json::json!({
                    "unit": unit, "repo": runner.repo, "job_id": runner.assigned_job_id,
                    "launch_job_id": runner.job_id,
                    "limit_bytes": stall.limit_bytes,
                    "max_events": stall.max_events, "some_avg10": stall.some_avg10,
                    "stall_total_us": stall.some_total_us,
                    "available_gib": self.sample.mem_available_gib, "slice_gib": self.sample.slice_gib,
                    "host_full_avg10": self.sample.memory_full_avg10,
                }),
            );
        }
    }

    /// Why jobs wait, at most every 30 seconds.
    fn report(
        &mut self,
        refused: &[(gh_runner_dispatcher::state::Pending, pool::Refusal)],
        held: usize,
        now: u64,
    ) {
        if (refused.is_empty() && held == 0) || now.saturating_sub(self.reported) < 30 {
            return;
        }
        self.reported = now;
        let mut reasons: BTreeMap<String, usize> = BTreeMap::new();
        for (_, r) in refused {
            *reasons.entry(format!("{r:?}")).or_default() += 1;
        }
        let oldest = self.state.pending.values().map(|p| p.first_seen).min();
        log(
            "waiting",
            serde_json::json!({ "pending": self.state.pending.len(), "oldest": oldest.map(|t| now.saturating_sub(t)), "held": held,
                "runners": self.state.runners.len(), "reasons": reasons, "head": self.head.as_ref().map(|h| &h.key),
                "slice_gib": self.sample.slice_gib, "available_gib": self.sample.mem_available_gib, "io": self.sample.io_full_avg10,
                "cpu": self.sample.cpu_some_avg10, "idle_cpus": self.sample.cpu_idle.map(|i| i.cpus) }),
        );
    }

    /// Notes when jobs of the measured label start, before `apply` forgets when they were received.
    fn note_starts(&mut self, events: &[JobEvent]) {
        let (Some(metrics), Some(shown)) = (&mut self.metrics, &self.config.metrics) else {
            return;
        };
        for event in events {
            let k = key(&event.repo, event.job_id);
            let runner = self.state.runners.get(&event.runner_name);
            let (Some(runner), Some(started)) = (runner, parse_rfc3339(&event.started)) else {
                continue;
            };
            if event.action == Action::Queued
                || event.label != shown.label
                || runner.repo != event.repo
                || runner.busy
            {
                continue;
            }
            metrics.start(
                &k,
                Start {
                    started: started * 1000,
                    created: parse_rfc3339(&event.created).map(|t| t * 1000),
                    received: self.state.pending.get(&k).map(|p| p.first_seen * 1000),
                    launched: runner.started * 1000,
                },
            );
        }
    }

    fn observe(&mut self) {
        let (Some(metrics), Some(shown)) = (&mut self.metrics, &self.config.metrics) else {
            return;
        };
        let now = now_ms();
        let runners: Vec<&Runner> = self.state.runners.values().collect();
        let measured = |busy: bool| {
            let of = |r: &&&Runner| r.label == shown.label && r.busy == busy;
            runners.iter().filter(of).count() as u64
        };
        let pending = self
            .state
            .pending
            .values()
            .filter(|p| p.label == shown.label);
        let mib = |gib: f64| (gib.max(0.0) * 1024.0).ceil() as u64;
        let bp = |percent: f64| (percent * 100.0).round() as u64;
        let warm = pool::warming_gib(&self.config, &runners, &self.sample, now / 1000);
        let mut gauges = BTreeMap::from([
            (
                "reservedMiB",
                mib(pool::reserved_gib(&self.config, &runners)),
            ),
            ("warmMiB", mib(warm)),
            (
                "agentPeak",
                runners.iter().filter(|r| r.kind == Kind::Agent).count() as u64,
            ),
            ("sharedCap", u64::from(self.config.limits.shared_max)),
        ]);
        gauges.extend(self.sample.slice_gib.map(|v| ("usedMiB", mib(v))));
        gauges.extend(self.sample.cpu_some_avg10.map(|v| ("cpuPsiBp", bp(v))));
        gauges.extend(
            self.sample
                .memory_full_avg10
                .map(|v| ("memoryPsiBp", bp(v))),
        );
        gauges.extend(self.sample.io_full_avg10.map(|v| ("ioPsiBp", bp(v))));
        let events = Path::new("/sys/fs/cgroup")
            .join(&self.config.slice)
            .join("memory.events");
        let oom_kills = std::fs::read_to_string(events).ok().and_then(|text| {
            text.lines()
                .find_map(|l| l.strip_prefix("oom_kill ")?.parse().ok())
        });
        let seen = Observation {
            queued: pending.clone().count() as u64,
            oldest_ms: pending
                .clone()
                .filter_map(|p| now.checked_sub(p.created.unwrap_or(p.first_seen) * 1000))
                .max(),
            starting: measured(false),
            running: measured(true),
            blocks: self.blocks.clone(),
            waits: pending
                .map(|p| {
                    let k = key(&p.repo, p.job_id);
                    let reason = self.reasons.get(&k).copied();
                    (k, reason)
                })
                .collect(),
            gauges,
            oom_kills,
        };
        if let Err(e) = metrics.observe(now, seen) {
            log(
                "metrics_failed",
                serde_json::json!({ "error": e.to_string() }),
            );
        }
    }

    /// Receives up to two batches. Messages are deleted only after the queue is saved.
    fn receive(&mut self, wait: u32) -> Result<bool, String> {
        for wait in [wait, 0] {
            let batch = match self.aws.receive(wait) {
                Ok(batch) => batch,
                Err(e) => {
                    log(
                        "receive_failed",
                        serde_json::json!({ "error": e.to_string() }),
                    );
                    // Back off without a busy loop; SQS long polling normally paces us.
                    std::thread::sleep(Duration::from_secs(5));
                    return Ok(false);
                }
            };
            let full = batch.entries.len() == SQS_BATCH;
            if batch.entries.is_empty() {
                return Ok(false);
            }
            self.note_starts(&batch.events);
            settle(
                &mut self.state,
                &self.config,
                &self.state_path,
                batch,
                now_secs(),
                |entries| self.aws.acknowledge(entries),
            )?;
            if !full {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn run(&mut self) -> Result<(), String> {
        self.adopt()?;
        self.save()?;
        log(
            "ready",
            serde_json::json!({ "pending": self.state.pending.len(), "runners": self.state.runners.len() }),
        );
        let mut more = false;
        loop {
            // Room appears when a job ends, which no event announces: poll briefly while jobs wait.
            let wait = match (more, self.state.pending.is_empty()) {
                (true, _) => 0,
                (false, false) => 1,
                (false, true) => 20,
            };
            let backlog = self.receive(wait)?;
            self.reap();
            self.poll_idle();
            self.drop_stale();
            more = self.schedule()? || backlog;
            self.observe();
            self.save()?;
        }
    }
}

fn plan(config: &Config, state: &State) -> serde_json::Value {
    let now = now_secs();
    // One reading gives no idle time, so high CPU pressure refuses here.
    let sample = Sample::read(config, &state.runners, &mut IdleMeter::default(), now);
    let out = select(
        config,
        state,
        &sample,
        &mut None,
        &mut IoPace::default(),
        &BTreeSet::new(),
        usize::MAX,
        now,
        random_id,
    );
    let started = out.picks.iter().map(|p| {
        serde_json::json!({ "job_id": p.job.job_id, "label": p.job.label, "start": true, "cpus": p.runner.cpus })
    });
    let refused = out.refused.iter().map(|(job, r)| {
        serde_json::json!({ "job_id": job.job_id, "label": job.label, "start": false, "reason": format!("{r:?}") })
    });
    serde_json::json!({ "decisions": started.chain(refused).collect::<Vec<_>>() })
}

/// Runs the acceptance test in a slot assembled by the same code as a job's.
fn slot_test(config: &Config, script: &str, base: &str, kind: Kind) -> Result<(), String> {
    let size = config
        .sizes
        .iter()
        .filter(|s| s.kind == kind)
        .min_by_key(|s| s.vcpu)
        .ok_or("no such kind configured")?;
    let id = random_id() & 0xffff;
    let unit = format!(
        "{}-{}-{}c-sync{id:04x}",
        config.unit_prefix,
        kind.as_str(),
        size.vcpu
    );
    let cpus = &config.cpus[..size.vcpu as usize];
    let path = std::env::var("PATH").unwrap_or_default();
    let mut cmd = unit_command(config, size, &unit, cpus, "slot-test/slot-test", &path);
    let slot = cmd.len() - 3;
    cmd.splice(
        slot..slot,
        [
            "--wait".to_string(),
            "--pipe".into(),
            format!("--setenv=SLOT_TEST_SCRIPT={script}"),
            format!("--setenv=SLOT_BASE_CLI={base}"),
        ],
    );
    let status = Command::new(&cmd[0])
        .args(&cmd[1..])
        .status()
        .map_err(|e| e.to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("the slot test failed ({status})"))
    }
}

fn run(args: &[String]) -> Result<(), String> {
    let config = || load_config(&arg(args, "--config").ok_or("--config is required")?);
    match args.get(1).map(String::as_str) {
        Some("check-config") => {
            let c = load_config(args.get(2).ok_or("usage: check-config <file>")?)?;
            println!(
                "{} sizes, {} cpus, budget {} GiB",
                c.sizes.len(),
                c.cpus.len(),
                c.memory.budget_gib
            );
            Ok(())
        }
        Some("plan") => {
            let state = arg(args, "--state").ok_or("--state is required")?;
            println!("{}", plan(&config()?, &State::load(Path::new(&state))));
            Ok(())
        }
        Some("slot-test") => {
            let kind = match arg(args, "--kind").as_deref() {
                None | Some("cli") => Kind::Cli,
                Some("gui") => Kind::Gui,
                Some(other) => return Err(format!("unknown kind {other}")),
            };
            let script = arg(args, "--script").ok_or("--script is required")?;
            let base = arg(args, "--base").ok_or("--base is required")?;
            slot_test(&config()?, &script, &base, kind)
        }
        Some("run") => {
            let config = config()?;
            std::fs::create_dir_all(&config.paths.run_dir).map_err(|e| e.to_string())?;
            let state_path = Path::new(&config.paths.run_dir).join("queue.json");
            let mut dispatcher = Dispatcher {
                aws: Aws::new(config.broker.clone()),
                state: State::load(&state_path),
                state_path,
                head: None,
                io: IoPace::default(),
                metrics: config
                    .metrics
                    .as_ref()
                    .map(|m| Metrics::new(Path::new(METRICS_FILE), now_ms(), m.revision.clone())),
                blocks: BTreeSet::new(),
                reasons: BTreeMap::new(),
                sample: Sample::default(),
                idle: IdleMeter::default(),
                checked: 0,
                reported: 0,
                stalls_reported: 0,
                config,
            };
            dispatcher.run()
        }
        _ => Err("usage: gh-runner-dispatcher run|plan|slot-test|check-config ...".into()),
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("gh-runner-dispatcher: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config() -> Config {
        Config::from_json(include_str!("../../../nix/tests/config.json")).unwrap()
    }

    fn batch() -> aws::Batch {
        aws::Batch {
            events: vec![JobEvent {
                action: Action::Queued,
                repo: "acme/app".into(),
                job_id: 1,
                label: "self-2vcpu-ubuntu-2404".into(),
                branch: "main".into(),
                runner_name: String::new(),
                created: String::new(),
                started: String::new(),
            }],
            entries: vec![serde_json::json!({ "Id": "0", "ReceiptHandle": "r0" })],
            discarded: 0,
        }
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn a_failed_save_acknowledges_nothing() {
        let dir = temp_dir("settle-fail");
        let path = dir.join("missing").join("queue.json");
        let mut state = State::load(&path);
        let mut acknowledged = false;
        let result = settle(&mut state, &config(), &path, batch(), 10, |_| {
            acknowledged = true;
            Ok(0)
        });
        assert!(result.is_err());
        assert!(!acknowledged);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_redelivered_message_does_not_queue_its_job_twice() {
        let dir = temp_dir("settle-again");
        let path = dir.join("queue.json");
        let k = key("acme/app", 1);
        let mut state = State::load(&path);
        // The first deletion is refused by SQS, the second call fails, the third succeeds.
        let replies = [Ok(1), Err(aws::Error::Other("timeout".into())), Ok(0)];
        for (now, reply) in (10..).zip(replies) {
            let mut entries = Vec::new();
            settle(&mut state, &config(), &path, batch(), now, |e| {
                // The job is on disk before its message is deleted.
                assert!(State::load(&path).pending.contains_key(&k));
                entries = e;
                reply
            })
            .unwrap();
            assert_eq!(entries, batch().entries);
            assert_eq!(state.pending.len(), 1);
            assert_eq!(state.pending[&k].first_seen, 10);
        }
        assert_eq!(State::load(&path), state);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
