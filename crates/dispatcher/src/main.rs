//! gh-runner-dispatcher
//!
//!   gh-runner-dispatcher run --config <config.json>
//!   gh-runner-dispatcher check-config <config.json>
//!   gh-runner-dispatcher plan --config <config.json> --state <queue.json>
//!
//! `plan` prints what `run` would start now from a saved queue and the live
//! host sample, without calling AWS (used by the NixOS VM test).

use gh_runner_core::{parse_unit_name, protocol, unit_name, Config};
use gh_runner_dispatcher::aws::{self, now_secs, Aws};
use gh_runner_dispatcher::pool::{self, Sample};
use gh_runner_dispatcher::state::{key, Runner, State};
use gh_runner_dispatcher::{live_units, unit_command};
use std::collections::BTreeSet;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

fn log(event: &str, fields: serde_json::Value) {
    let mut line = serde_json::json!({ "event": event });
    if let (Some(line), Some(fields)) = (line.as_object_mut(), fields.as_object()) {
        line.extend(fields.clone());
    }
    println!("{line}");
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

struct Dispatcher {
    config: Config,
    aws: Aws,
    state: State,
    state_path: PathBuf,
}

impl Dispatcher {
    fn save(&self) -> Result<(), String> {
        self.state
            .save(&self.state_path)
            .map_err(|e| format!("save {}: {e}", self.state_path.display()))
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

    /// Forgets runners whose unit has ended and deletes their registration.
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
        for runner in gone {
            match self
                .aws
                .call::<serde_json::Value>(&protocol::Request::Release {
                    repo: &runner.repo,
                    runner_id: runner.runner_id,
                }) {
                Ok(_) | Err(aws::Error::Status(400..=499, _)) => {
                    self.state.runners.remove(&runner.unit);
                    log("reaped", serde_json::json!({ "unit": runner.unit }));
                }
                Err(e) => log(
                    "release_failed",
                    serde_json::json!({ "unit": runner.unit, "error": e.to_string() }),
                ),
            }
        }
    }

    fn schedule(&mut self) {
        let now = now_secs();
        let path = std::env::var("PATH").unwrap_or_default();
        let mut launched = 0;
        for candidate in self.state.candidates(&self.config, now) {
            if launched >= self.config.limits.jit_parallelism * 4 {
                break;
            }
            let Some(size) = self.config.size(&candidate.label).cloned() else {
                continue;
            };
            let sample = Sample::read();
            let others = self
                .state
                .pending
                .values()
                .any(|p| p.repo != candidate.repo);
            let runners: Vec<&Runner> = self.state.runners.values().collect();
            let cpus = match pool::admit(
                &self.config,
                &runners,
                &sample,
                &size,
                &candidate.repo,
                &candidate.branch,
                others,
                now,
            ) {
                Ok(cpus) => cpus,
                Err(refusal) => {
                    log(
                        "wait",
                        serde_json::json!({ "repo": candidate.repo, "job_id": candidate.job_id, "reason": format!("{refusal:?}") }),
                    );
                    continue;
                }
            };
            let unit = unit_name(&self.config.unit_prefix, size.kind, size.vcpu, random_id());
            let k = key(&candidate.repo, candidate.job_id);
            let request = protocol::Request::Jit {
                repo: &candidate.repo,
                job_id: candidate.job_id,
                label: &candidate.label,
                name: &unit,
                retry: candidate.attempts > 0,
            };
            let jit: protocol::Jit = match self.aws.call(&request) {
                Ok(jit) => jit,
                Err(aws::Error::Status(409, body)) => {
                    // No longer queued (or a closed attempt): drop it.
                    self.state.pending.remove(&k);
                    log(
                        "not_queued",
                        serde_json::json!({ "key": k, "detail": body }),
                    );
                    continue;
                }
                Err(e) => {
                    self.state.defer(&k, now);
                    log(
                        "jit_failed",
                        serde_json::json!({ "key": k, "error": e.to_string() }),
                    );
                    continue;
                }
            };
            let owner = candidate
                .repo
                .split('/')
                .next()
                .unwrap_or_default()
                .to_string();
            self.state.runners.insert(
                unit.clone(),
                Runner {
                    unit: unit.clone(),
                    repo: candidate.repo.clone(),
                    label: candidate.label.clone(),
                    branch: candidate.branch.clone(),
                    kind: size.kind,
                    runner_id: jit.runner_id,
                    started: now,
                    cpus: cpus.clone(),
                    busy: false,
                },
            );
            // The registration exists from here on; persist it before starting the unit.
            if let Err(e) = self.save() {
                log("save_failed", serde_json::json!({ "error": e }));
            }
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
            let secret = Path::new(&self.config.paths.run_dir).join(format!("{unit}.env"));
            let started = write_secret(&secret, &content)
                .map_err(|e| e.to_string())
                .and_then(|()| {
                    let cmd = unit_command(&self.config, &size, &unit, &cpus, &owner, &path);
                    let status = Command::new(&cmd[0])
                        .args(&cmd[1..])
                        .status()
                        .map_err(|e| e.to_string())?;
                    if status.success() {
                        Ok(())
                    } else {
                        Err(format!("systemd-run exited with {status}"))
                    }
                });
            match started {
                Ok(()) => {
                    launched += 1;
                    log(
                        "started",
                        serde_json::json!({ "unit": unit, "repo": candidate.repo, "job_id": candidate.job_id, "label": candidate.label }),
                    );
                }
                Err(e) => {
                    let _ = std::fs::remove_file(&secret);
                    self.state.defer(&k, now);
                    // The unit never ran; reap releases the registration.
                    log(
                        "start_failed",
                        serde_json::json!({ "unit": unit, "error": e }),
                    );
                }
            }
        }
    }

    fn run(&mut self) -> Result<(), String> {
        loop {
            match self.aws.receive(20) {
                Ok((events, entries)) => {
                    let now = now_secs();
                    for event in &events {
                        self.state.apply(&self.config, event, now);
                    }
                    self.save()?;
                    match self.aws.acknowledge(entries) {
                        Ok(0) => {}
                        Ok(failed) => log("ack_partial", serde_json::json!({ "failed": failed })),
                        Err(e) => log("ack_failed", serde_json::json!({ "error": e.to_string() })),
                    }
                }
                Err(e) => {
                    log(
                        "receive_failed",
                        serde_json::json!({ "error": e.to_string() }),
                    );
                    // Back off without a busy loop; SQS long polling normally paces us.
                    std::thread::park_timeout(std::time::Duration::from_secs(5));
                }
            }
            self.reap();
            self.schedule();
            self.save()?;
        }
    }
}

fn plan(config: &Config, state: &State) -> serde_json::Value {
    let now = now_secs();
    let sample = Sample::read();
    let mut runners: Vec<Runner> = state.runners.values().cloned().collect();
    let mut decisions = Vec::new();
    for candidate in state.candidates(config, now) {
        let Some(size) = config.size(&candidate.label) else {
            continue;
        };
        let refs: Vec<&Runner> = runners.iter().collect();
        let others = state.pending.values().any(|p| p.repo != candidate.repo);
        match pool::admit(config, &refs, &sample, size, &candidate.repo, &candidate.branch, others, now) {
            Ok(cpus) => {
                decisions.push(serde_json::json!({ "job_id": candidate.job_id, "label": candidate.label, "start": true, "cpus": cpus }));
                runners.push(Runner {
                    unit: format!("planned-{}", candidate.job_id),
                    repo: candidate.repo.clone(),
                    label: candidate.label.clone(),
                    branch: candidate.branch.clone(),
                    kind: size.kind,
                    runner_id: 0,
                    started: now,
                    cpus,
                    busy: false,
                });
            }
            Err(refusal) => decisions.push(serde_json::json!({ "job_id": candidate.job_id, "label": candidate.label, "start": false, "reason": format!("{refusal:?}") })),
        }
    }
    serde_json::json!({ "decisions": decisions })
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    let result = match args.get(1).map(String::as_str) {
        Some("check-config") => args
            .get(2)
            .ok_or_else(|| "usage: check-config <file>".to_string())
            .and_then(|p| load_config(p))
            .map(|c| {
                println!(
                    "{} sizes, {} cpus, budget {} GiB",
                    c.sizes.len(),
                    c.cpus.len(),
                    c.memory.budget_gib
                );
            }),
        Some("plan") => (|| {
            let config = load_config(&arg(&args, "--config").ok_or("--config is required")?)?;
            let state = State::load(Path::new(
                &arg(&args, "--state").ok_or("--state is required")?,
            ));
            println!("{}", plan(&config, &state));
            Ok(())
        })(),
        Some("run") => (|| {
            let config = load_config(&arg(&args, "--config").ok_or("--config is required")?)?;
            std::fs::create_dir_all(&config.paths.run_dir).map_err(|e| e.to_string())?;
            let state_path = Path::new(&config.paths.run_dir).join("queue.json");
            let mut state = State::load(&state_path);
            // Units of a previous dispatcher keep running; drop names that are not ours.
            state
                .runners
                .retain(|unit, _| parse_unit_name(&config.unit_prefix, unit).is_some());
            let aws = Aws::new(config.broker.clone());
            let mut dispatcher = Dispatcher {
                config,
                aws,
                state,
                state_path,
            };
            dispatcher.run()
        })(),
        _ => Err("usage: gh-runner-dispatcher run|plan|check-config ...".to_string()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("gh-runner-dispatcher: {e}");
            ExitCode::FAILURE
        }
    }
}
