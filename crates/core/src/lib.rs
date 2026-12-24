//! Types shared by the runtime tools.
//!
//! Every threshold and label comes from the JSON file that the NixOS module
//! renders (`services.ephemeral-runner.*`). Nothing here hard-codes a
//! capacity, a label prefix, an owner or an address.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// What a runner unit runs: the CLI base, the GUI base, or the CLI base with
/// shared CPU for jobs that mostly wait on remote services.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, PartialOrd, Ord)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Cli,
    Gui,
    Agent,
}

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Cli => "cli",
            Kind::Gui => "gui",
            Kind::Agent => "agent",
        }
    }

    /// The base the slot boots: agent jobs use the CLI base.
    pub fn slot_kind(self) -> &'static str {
        match self {
            Kind::Gui => "gui",
            Kind::Cli | Kind::Agent => "cli",
        }
    }
}

/// One row of the label table computed by `nix/lib.nix`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Size {
    pub label: String,
    pub kind: Kind,
    pub vcpu: u32,
    /// systemd `MemoryMax` of the unit.
    #[serde(rename = "memMaxGiB")]
    pub mem_max_gib: f64,
    /// What a running unit subtracts from the memory budget.
    #[serde(rename = "reserveGiB")]
    pub reserve_gib: f64,
    /// What a starting unit is expected to grow to while it warms up.
    #[serde(rename = "growthGiB")]
    pub growth_gib: f64,
    /// Shared sizes do not take dedicated CPUs; they are limited by `CPUQuota`.
    pub shared: bool,
    pub cpu_quota_percent: Option<u32>,
    pub cpu_weight: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Memory {
    #[serde(rename = "budgetGiB")]
    pub budget_gib: f64,
    #[serde(rename = "floorGiB")]
    pub floor_gib: f64,
    /// The slice's `MemoryHigh`: the ceiling for its working set plus the expected growth.
    #[serde(rename = "highGiB")]
    pub high_gib: f64,
    /// Seconds after start during which a unit counts as its full increment.
    pub warmup_sec: u64,
    pub shared_warmup_sec: u64,
}

/// Host PSI `avg10` ceilings, in percent. Admission accounts for unit-local memory stalls
/// and allows paced launches while IO pressure falls.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Pressure {
    pub cpu_some_avg10_max: f64,
    pub memory_full_avg10_max: f64,
    pub io_full_avg10_max: f64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Limits {
    pub gui_max: u32,
    pub agent_max: u32,
    pub shared_max: u32,
    pub jit_parallelism: u32,
    /// Fraction of the dedicated CPUs one non-priority repository may hold while others wait.
    pub repo_cpu_share: f64,
    /// Seconds after which a waiting job goes before newer ones and keeps its place when it does not fit.
    pub head_wait_sec: u64,
}

/// Five-minute admission metrics of one label, shown read-only to the jobs of `repos`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Metrics {
    pub label: String,
    pub repos: Vec<String>,
    /// The commit this host runs, if known.
    pub revision: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BranchCap {
    pub repos: Vec<String>,
    pub branch_prefix: String,
    pub max: u32,
}

/// A branch group that keeps to a share of the CPU pool, but only while jobs outside it wait.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BranchShare {
    pub repos: Vec<String>,
    pub branch_prefix: String,
    /// Fraction of the CPU pool, counted in the vCPUs of the labels (shared and agent sizes too).
    pub cpu_share: f64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Broker {
    pub region: String,
    pub url: String,
    pub queue_url: String,
    pub signing_helper: String,
    pub certificate: String,
    pub private_key: String,
    pub trust_anchor_arn: String,
    pub profile_arn: String,
    pub role_arn: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Paths {
    pub state_dir: String,
    pub run_dir: String,
    /// The `gh-runner-slot` executable that builds and destroys one job environment.
    pub slot: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    pub sizes: Vec<Size>,
    pub cpus: Vec<u32>,
    pub memory: Memory,
    pub pressure: Pressure,
    pub limits: Limits,
    pub owners: Vec<String>,
    pub priority_repos: Vec<String>,
    pub branch_caps: Vec<BranchCap>,
    pub branch_shares: Vec<BranchShare>,
    pub metrics: Option<Metrics>,
    pub slice: String,
    pub unit_prefix: String,
    pub broker: Broker,
    pub paths: Paths,
}

impl Config {
    pub fn from_json(text: &str) -> Result<Self, String> {
        let config: Config = serde_json::from_str(text).map_err(|e| format!("config: {e}"))?;
        config.validate()?;
        Ok(config)
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.sizes.is_empty() {
            return Err("config: no sizes".into());
        }
        let mut seen = BTreeMap::new();
        for size in &self.sizes {
            if seen.insert(size.label.clone(), ()).is_some() {
                return Err(format!("config: duplicate label {}", size.label));
            }
            if size.vcpu == 0 || size.mem_max_gib <= 0.0 || size.reserve_gib < 0.0 {
                return Err(format!("config: invalid size {}", size.label));
            }
            if !size.shared && size.vcpu as usize > self.cpus.len() {
                return Err(format!(
                    "config: {} needs more CPUs than the pool has",
                    size.label
                ));
            }
        }
        if !valid_unit_prefix(&self.unit_prefix) {
            return Err("config: unit prefix must be lowercase letters, digits and dashes".into());
        }
        Ok(())
    }

    pub fn size(&self, label: &str) -> Option<&Size> {
        self.sizes.iter().find(|s| s.label == label)
    }

    /// The size a unit name stands for (units adopted without a saved label).
    pub fn size_of_unit(&self, unit: &str) -> Option<&Size> {
        let (kind, vcpu, _) = parse_unit_name(&self.unit_prefix, unit)?;
        self.sizes.iter().find(|s| s.kind == kind && s.vcpu == vcpu)
    }

    pub fn serves(&self, repo: &str) -> bool {
        valid_repo(repo)
            && self
                .owners
                .iter()
                .any(|o| repo.split('/').next() == Some(o.as_str()))
    }

    pub fn priority(&self, repo: &str) -> u8 {
        if self.priority_repos.iter().any(|p| glob(p, repo)) {
            0
        } else {
            1
        }
    }
}

fn valid_unit_prefix(prefix: &str) -> bool {
    !prefix.is_empty()
        && prefix.len() <= 32
        && prefix
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// `owner/name` with the characters GitHub allows.
pub fn valid_repo(repo: &str) -> bool {
    let mut parts = repo.split('/');
    let (Some(owner), Some(name), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    !owner.is_empty()
        && owner.len() <= 39
        && owner
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        && !name.is_empty()
        && name.len() <= 100
        && name != "."
        && name != ".."
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

/// Shell-style glob with `*` only, enough for `owner/*` patterns.
pub fn glob(pattern: &str, text: &str) -> bool {
    match pattern.split_once('*') {
        None => pattern == text,
        Some((head, rest)) => {
            let Some(tail) = text.strip_prefix(head) else {
                return false;
            };
            (0..=tail.len()).any(|i| tail.is_char_boundary(i) && glob(rest, &tail[i..]))
        }
    }
}

/// The unit (and runner) name: `<prefix>-<kind>-<vcpu>c-<8 hex>`. The broker
/// accepts only names of this shape for the label they claim.
pub fn unit_name(prefix: &str, kind: Kind, vcpu: u32, id: u32) -> String {
    format!("{prefix}-{}-{vcpu}c-{id:08x}", kind.as_str())
}

pub fn parse_unit_name(prefix: &str, name: &str) -> Option<(Kind, u32, String)> {
    let rest = name.strip_prefix(prefix)?.strip_prefix('-')?;
    let (kind, rest) = rest.split_once('-')?;
    let kind = match kind {
        "cli" => Kind::Cli,
        "gui" => Kind::Gui,
        "agent" => Kind::Agent,
        _ => return None,
    };
    let (vcpu, id) = rest.split_once("c-")?;
    let vcpu: u32 = vcpu.parse().ok()?;
    if id.len() != 8
        || !id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return None;
    }
    Some((kind, vcpu, id.to_string()))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Action {
    Queued,
    InProgress,
    Completed,
}

/// A `workflow_job` event as the dispatcher uses it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct JobEvent {
    pub action: Action,
    pub repo: String,
    pub job_id: u64,
    pub label: String,
    pub branch: String,
    pub runner_name: String,
    /// GitHub's `created_at` and `started_at`, as sent.
    pub created: String,
    pub started: String,
}

const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;

fn text(value: &Value, limit: usize) -> String {
    match value.as_str() {
        Some(s) if s.len() <= limit => s.to_string(),
        _ => String::new(),
    }
}

/// Parses an SQS message body (an EventBridge envelope around a GitHub
/// `workflow_job` webhook). Anything malformed or forged is `None`.
pub fn parse_event(body: &str) -> Option<JobEvent> {
    let message: Value = serde_json::from_str(body).ok()?;
    let detail = message.get("detail")?;
    let job = detail.get("workflow_job")?;
    let repository = detail.get("repository")?;
    let full_name = repository.get("full_name")?.as_str()?;
    if !valid_repo(full_name) {
        return None;
    }
    let owner = full_name.split('/').next()?;
    // The EventBridge rule binds the owner through full_name; an owner.login that disagrees was forged.
    if let Some(login) = repository.get("owner").and_then(|o| o.get("login")) {
        if login.as_str() != Some(owner) {
            return None;
        }
    }
    let action = match detail.get("action")?.as_str()? {
        "queued" => Action::Queued,
        "in_progress" => Action::InProgress,
        "completed" => Action::Completed,
        _ => return None,
    };
    let labels = job.get("labels")?.as_array()?;
    let [label] = labels.as_slice() else {
        return None;
    };
    let label = label.as_str().filter(|l| l.len() <= 64)?;
    let job_id = job
        .get("id")?
        .as_u64()
        .filter(|&id| id > 0 && id <= MAX_SAFE_INTEGER)?;
    Some(JobEvent {
        action,
        repo: full_name.to_string(),
        job_id,
        label: label.to_string(),
        branch: text(job.get("head_branch").unwrap_or(&Value::Null), 1024),
        runner_name: text(job.get("runner_name").unwrap_or(&Value::Null), 256),
        created: text(job.get("created_at").unwrap_or(&Value::Null), 40),
        started: text(job.get("started_at").unwrap_or(&Value::Null), 40),
    })
}

/// Requests and replies of the broker (see `broker/README.md`).
pub mod protocol {
    use serde::{Deserialize, Serialize};
    use std::collections::BTreeMap;

    #[derive(Debug, Serialize)]
    #[serde(tag = "op", rename_all = "lowercase")]
    pub enum Request<'a> {
        Jit {
            repo: &'a str,
            job_id: u64,
            label: &'a str,
            name: &'a str,
            retry: bool,
        },
        Runner {
            repo: &'a str,
            runner_id: u64,
        },
        Release {
            repo: &'a str,
            runner_id: u64,
        },
        Jobs {
            repo: &'a str,
            job_ids: &'a [u64],
        },
    }

    #[derive(Debug, Deserialize)]
    pub struct Jit {
        pub runner_id: u64,
        pub encoded_jit_config: String,
        #[serde(default)]
        pub env: BTreeMap<String, String>,
    }

    #[derive(Debug, Deserialize)]
    pub struct RunnerStatus {
        pub status: String,
        pub busy: bool,
    }

    #[derive(Debug, Deserialize)]
    pub struct Jobs {
        pub jobs: BTreeMap<String, String>,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(action: &str, labels: &str, extra: &str) -> String {
        format!(
            r#"{{"detail-type":"workflow_job","detail":{{"action":"{action}","workflow_job":{{"id":42,"labels":{labels},"head_branch":"main"{extra}}},"repository":{{"full_name":"acme/app","owner":{{"login":"acme"}}}}}}}}"#
        )
    }

    #[test]
    fn parses_a_queued_job() {
        let e = parse_event(&event("queued", r#"["self-2vcpu-ubuntu-2404"]"#, "")).unwrap();
        assert_eq!(e.action, Action::Queued);
        assert_eq!(e.repo, "acme/app");
        assert_eq!(e.job_id, 42);
        assert_eq!(e.label, "self-2vcpu-ubuntu-2404");
        assert_eq!(e.branch, "main");
    }

    #[test]
    fn rejects_multiple_labels_and_forged_owners() {
        assert!(parse_event(&event("queued", r#"["a","b"]"#, "")).is_none());
        assert!(parse_event(&event("waiting", r#"["a"]"#, "")).is_none());
        let forged =
            event("queued", r#"["a"]"#, "").replace(r#""login":"acme""#, r#""login":"other""#);
        assert!(parse_event(&forged).is_none());
        assert!(parse_event("not json").is_none());
    }

    #[test]
    fn unit_names_round_trip() {
        let name = unit_name("gh-job", Kind::Agent, 4, 0xdead_beef);
        assert_eq!(name, "gh-job-agent-4c-deadbeef");
        assert_eq!(
            parse_unit_name("gh-job", &name),
            Some((Kind::Agent, 4, "deadbeef".into()))
        );
        assert_eq!(parse_unit_name("gh-job", "gh-job-cli-2c-DEADBEEF"), None);
        assert_eq!(parse_unit_name("gh-job", "other-cli-2c-deadbeef"), None);
    }

    #[test]
    fn globs_and_repos() {
        assert!(glob("acme/*", "acme/app"));
        assert!(!glob("acme/*", "other/app"));
        assert!(glob("*", "x/y"));
        assert!(valid_repo("acme/app.rs"));
        assert!(!valid_repo("acme/../x"));
        assert!(!valid_repo("acme/.."));
    }
}
