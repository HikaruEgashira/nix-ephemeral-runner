//! The dispatcher's queue and its runners, persisted to `<runDir>/queue.json`
//! before SQS messages are acknowledged, so a restart loses nothing it acknowledged.
//!
//! A JIT runner is bound to a label, not to a job: a runner started for job A
//! may pick up job B of the same repository and label. A job therefore leaves
//! the queue only when GitHub reports it `in_progress` or `completed` (or the
//! broker answers 409), and the dispatcher starts a runner for a repository and
//! label only while queued jobs outnumber runners that have not picked one up.

use crate::aws::parse_rfc3339;
use gh_runner_core::{Action, Config, JobEvent, Kind};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::io::Write;
use std::path::Path;

/// How long a finished job is remembered, so a late `queued` does not requeue it.
pub const FINISHED_TTL: u64 = 3600;
/// Runners one job may get in a row before the launches back off. GitHub can leave a job `queued`
/// after its run has ended; such a job is never picked up and would be launched for ever.
const FREE_LAUNCHES: u32 = 2;
const MAX_DELAY: u64 = 1800;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Pending {
    pub repo: String,
    pub job_id: u64,
    pub label: String,
    pub branch: String,
    pub first_seen: u64,
    /// Unix seconds of GitHub's `created_at`, when known.
    #[serde(default)]
    pub created: Option<u64>,
    /// Not before this time (back-off after a failed launch).
    #[serde(default)]
    pub not_before: u64,
    /// Runners started for this job that nothing picked up, or failed attempts.
    #[serde(default)]
    pub attempts: u32,
    /// When the broker last confirmed that the job is still queued.
    #[serde(default)]
    pub checked: u64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Runner {
    pub unit: String,
    pub repo: String,
    pub label: String,
    pub branch: String,
    pub kind: Kind,
    /// 0 until the broker has registered it, and for adopted units without a record.
    pub runner_id: u64,
    pub started: u64,
    pub cpus: Vec<u32>,
    #[serde(default)]
    pub busy: bool,
    /// The job this runner was started for.
    #[serde(default)]
    pub job_id: u64,
    /// The job GitHub actually assigned, once the event arrives.
    #[serde(default)]
    pub assigned_job_id: Option<u64>,
    #[serde(default)]
    pub polled: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct State {
    pub version: u32,
    pub pending: BTreeMap<String, Pending>,
    pub runners: BTreeMap<String, Runner>,
    /// `repo#job_id` → when it was seen in progress or completed.
    pub finished: BTreeMap<String, u64>,
}

pub fn key(repo: &str, job_id: u64) -> String {
    format!("{repo}#{job_id}")
}

/// Reads the queue of the Python dispatcher this one replaced (same path, no `version`), so that a
/// host can switch without losing the jobs it has acknowledged.
fn legacy(value: &Value) -> Option<State> {
    let seconds = |v: &Value| v.as_f64().map(|t| t as u64);
    let mut state = State {
        version: 1,
        ..State::default()
    };
    for row in value.get("pending")?.as_array()? {
        let (Some(repo), Some(job_id)) = (row[0].as_str(), row[1].as_u64()) else {
            continue;
        };
        let item = &row[2]; // [label, kind, vcpu, heal, created, received]
        let Some(label) = item[0].as_str() else {
            continue;
        };
        state.pending.insert(
            key(repo, job_id),
            Pending {
                repo: repo.into(),
                job_id,
                label: label.into(),
                branch: String::new(),
                first_seen: seconds(&item[5]).unwrap_or(0),
                created: item[4].as_str().and_then(parse_rfc3339),
                not_before: 0,
                attempts: 0,
                checked: 0,
            },
        );
    }
    for row in value["finished"].as_array().into_iter().flatten() {
        if let (Some(repo), Some(job_id), Some(at)) =
            (row[0].as_str(), row[1].as_u64(), seconds(&row[2]))
        {
            state.finished.insert(key(repo, job_id), at);
        }
    }
    for row in value["runners"].as_array().into_iter().flatten() {
        let (Some(unit), Some(repo), Some(label)) = (
            row["unit"].as_str(),
            row["repo"].as_str(),
            row["label"].as_str(),
        ) else {
            continue;
        };
        let Ok(kind) = serde_json::from_value::<Kind>(row["kind"].clone()) else {
            continue;
        };
        let started = seconds(&row["started"]).unwrap_or(0);
        state.runners.insert(
            unit.into(),
            Runner {
                unit: unit.into(),
                repo: repo.into(),
                label: label.into(),
                branch: String::new(),
                kind,
                runner_id: row["id"].as_u64().unwrap_or(0),
                started,
                cpus: Vec::new(),
                busy: row["busy"].as_bool().unwrap_or(false),
                job_id: row["job_id"].as_u64().unwrap_or(0),
                assigned_job_id: None,
                polled: started,
            },
        );
    }
    Some(state)
}

impl State {
    pub fn load(path: &Path) -> State {
        std::fs::read_to_string(path)
            .ok()
            .and_then(|text| serde_json::from_str::<Value>(&text).ok())
            .and_then(|value| match value.get("version") {
                Some(_) => serde_json::from_value::<State>(value)
                    .ok()
                    .filter(|s| s.version == 1),
                None => legacy(&value),
            })
            .unwrap_or(State {
                version: 1,
                ..State::default()
            })
    }

    /// Writes a sibling file and renames it into place.
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        let tmp = path.with_extension("json.new");
        let mut file = std::fs::File::create(&tmp)?;
        file.write_all(&serde_json::to_vec(self).map_err(std::io::Error::other)?)?;
        file.sync_all()?;
        std::fs::rename(tmp, path)
    }

    /// Applies one event. Events for labels or owners this host does not serve are ignored.
    pub fn apply(&mut self, config: &Config, event: &JobEvent, now: u64) {
        if config.size(&event.label).is_none() || !config.serves(&event.repo) {
            return;
        }
        let k = key(&event.repo, event.job_id);
        match event.action {
            Action::Queued => {
                if self.finished.contains_key(&k) {
                    return;
                }
                self.pending.entry(k).or_insert_with(|| Pending {
                    repo: event.repo.clone(),
                    job_id: event.job_id,
                    label: event.label.clone(),
                    branch: event.branch.clone(),
                    first_seen: now,
                    created: parse_rfc3339(&event.created),
                    not_before: 0,
                    attempts: 0,
                    checked: now,
                });
            }
            Action::InProgress | Action::Completed => {
                self.pending.remove(&k);
                self.finished.insert(k.clone(), now);
                let mut runner = self
                    .runners
                    .get_mut(&event.runner_name)
                    .filter(|r| r.repo == event.repo && r.label == event.label);
                if let Some(runner) = runner.as_deref_mut() {
                    // The broker can report busy before the event identifies the job.
                    runner.assigned_job_id = Some(event.job_id);
                }
                if let Some(runner) = runner.filter(|r| !r.busy) {
                    runner.busy = true;
                    runner.branch.clone_from(&event.branch);
                    // It took another job than the one it was started for: that start was not wasted.
                    let origin = key(&runner.repo, runner.job_id);
                    if origin != k {
                        if let Some(p) = self.pending.get_mut(&origin) {
                            p.attempts = p.attempts.saturating_sub(1);
                            p.not_before = 0;
                        }
                    }
                }
            }
        }
        self.finished
            .retain(|_, seen| now.saturating_sub(*seen) < FINISHED_TTL);
    }

    /// Applies one batch, saves it, and only then acknowledges its messages. When `save` fails the
    /// messages stay in the queue and come back; `apply` makes the redelivery harmless.
    pub fn commit<E>(
        &mut self,
        config: &Config,
        events: &[JobEvent],
        now: u64,
        save: impl FnOnce(&State) -> Result<(), E>,
        acknowledge: impl FnOnce(),
    ) -> Result<(), E> {
        for event in events {
            self.apply(config, event, now);
        }
        save(self)?;
        acknowledge();
        Ok(())
    }

    /// Queued jobs for which a new runner may start: per repository and label, only as many as
    /// queued jobs exceed runners that have not picked up a job yet. Jobs that have waited
    /// `head_wait_sec` go first, oldest first; the others follow by priority and age.
    pub fn candidates(&self, config: &Config, now: u64) -> Vec<Pending> {
        let mut idle: BTreeMap<(&str, &str), usize> = BTreeMap::new();
        for runner in self.runners.values().filter(|r| !r.busy) {
            *idle
                .entry((runner.repo.as_str(), runner.label.as_str()))
                .or_default() += 1;
        }
        let mut queued: Vec<&Pending> = self.pending.values().collect();
        queued.sort_by_key(|p| {
            let aged = now.saturating_sub(p.first_seen) >= config.limits.head_wait_sec;
            let priority = config.priority(&p.repo);
            (
                !aged,
                if aged { 0 } else { priority },
                p.first_seen,
                p.job_id,
            )
        });
        let mut out = Vec::new();
        for p in queued {
            let slot = idle.entry((p.repo.as_str(), p.label.as_str())).or_default();
            if *slot > 0 {
                *slot -= 1;
                continue;
            }
            if p.not_before <= now {
                out.push(p.clone());
            }
        }
        out
    }

    /// A launch failed: 10 s, then doubling, capped at 30 minutes.
    pub fn defer(&mut self, k: &str, now: u64) {
        if let Some(p) = self.pending.get_mut(k) {
            p.attempts += 1;
            let delay = 10u64
                .saturating_mul(1 << p.attempts.min(12).saturating_sub(1))
                .min(MAX_DELAY);
            p.not_before = now + delay;
        }
    }

    /// A runner was started for the job. From the third in a row on, the next one waits.
    pub fn launched(&mut self, k: &str, now: u64) {
        if let Some(p) = self.pending.get_mut(k) {
            p.attempts += 1;
            if p.attempts > FREE_LAUNCHES {
                let shift = (p.attempts - FREE_LAUNCHES - 1).min(12);
                p.not_before = now + (60u64 << shift).min(MAX_DELAY);
            }
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::tests::config;

    pub fn ev(action: Action, job: u64, runner: &str) -> JobEvent {
        JobEvent {
            action,
            repo: "acme/app".into(),
            job_id: job,
            label: "self-2vcpu-ubuntu-2404".into(),
            branch: "main".into(),
            runner_name: runner.into(),
            created: "2026-12-22T00:00:00Z".into(),
            started: String::new(),
        }
    }

    pub fn idle(unit: &str, job_id: u64) -> Runner {
        Runner {
            unit: unit.into(),
            repo: "acme/app".into(),
            label: "self-2vcpu-ubuntu-2404".into(),
            branch: "main".into(),
            kind: Kind::Cli,
            runner_id: 7,
            started: 10,
            cpus: vec![0, 1],
            busy: false,
            job_id,
            assigned_job_id: None,
            polled: 10,
        }
    }

    #[test]
    fn a_job_leaves_the_queue_only_when_it_starts() {
        let c = config();
        let mut s = State::default();
        s.apply(&c, &ev(Action::Queued, 1, ""), 10);
        s.apply(&c, &ev(Action::Queued, 1, ""), 11);
        assert_eq!(s.pending.len(), 1);
        s.apply(&c, &ev(Action::InProgress, 1, ""), 12);
        assert!(s.pending.is_empty());
        // A late queued after in_progress does not requeue it.
        s.apply(&c, &ev(Action::Queued, 1, ""), 13);
        assert!(s.pending.is_empty());
    }

    #[test]
    fn a_batch_is_acknowledged_only_after_it_was_saved() {
        let c = config();
        let dir = std::env::temp_dir().join(format!("commit-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("queue.json");
        let mut s = State {
            version: 1,
            ..State::default()
        };
        let unit = "gh-job-cli-2c-00000001";
        s.runners.insert(unit.into(), idle(unit, 1));
        let events = [
            ev(Action::Queued, 1, ""),
            ev(Action::Queued, 2, ""),
            ev(Action::Completed, 3, ""),
        ];

        // The save fails: nothing is acknowledged, so SQS delivers the batch again.
        let failed = s.commit(
            &c,
            &events,
            10,
            |s| s.save(&dir.join("missing/queue.json")),
            || panic!("acknowledged without a saved state"),
        );
        assert!(failed.is_err());

        // The second delivery adds nothing, and by the time of the acknowledgement the file holds
        // the whole batch.
        let mut acknowledged = None;
        s.commit(
            &c,
            &events,
            20,
            |s| s.save(&path),
            || acknowledged = Some(State::load(&path)),
        )
        .unwrap();
        assert_eq!(s.pending.len(), 2);
        assert_eq!(s.pending["acme/app#1"].first_seen, 10);
        assert_eq!(acknowledged.as_ref(), Some(&s));

        // Messages whose deletion failed come back too: still the same queue.
        s.commit(&c, &events[..2], 30, |s| s.save(&path), || {})
            .unwrap();
        assert_eq!(acknowledged, Some(State::load(&path)));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn idle_runners_cover_queued_jobs_of_their_label() {
        let c = config();
        let mut s = State::default();
        s.apply(&c, &ev(Action::Queued, 1, ""), 10);
        s.apply(&c, &ev(Action::Queued, 2, ""), 11);
        let unit = "gh-job-cli-2c-00000001";
        s.runners.insert(unit.into(), idle(unit, 1));
        s.launched(&key("acme/app", 1), 11);
        let c1 = s.candidates(&c, 20);
        assert_eq!(c1.len(), 1);
        assert_eq!(c1[0].job_id, 2);
        // The runner picked up job 2 instead of job 1: job 1 still needs one, and is not charged.
        s.apply(&c, &ev(Action::InProgress, 2, unit), 21);
        assert_eq!(s.runners[unit].assigned_job_id, Some(2));
        assert_eq!(s.runners[unit].job_id, 1);
        let c2 = s.candidates(&c, 22);
        assert_eq!(c2.iter().map(|p| p.job_id).collect::<Vec<_>>(), vec![1]);
        assert_eq!(c2[0].attempts, 0);
    }

    #[test]
    fn a_busy_poll_before_the_event_does_not_hide_the_assigned_job() {
        let mut s = State::default();
        let unit = "gh-job-cli-2c-00000001";
        let mut runner = idle(unit, 1);
        runner.busy = true;
        s.runners.insert(unit.into(), runner);
        s.apply(&config(), &ev(Action::InProgress, 2, unit), 21);
        assert_eq!(s.runners[unit].assigned_job_id, Some(2));
    }

    #[test]
    fn ignores_foreign_labels_and_owners() {
        let c = config();
        let mut s = State::default();
        let mut e = ev(Action::Queued, 1, "");
        e.label = "ubuntu-latest".into();
        s.apply(&c, &e, 1);
        let mut e = ev(Action::Queued, 2, "");
        e.repo = "stranger/app".into();
        s.apply(&c, &e, 1);
        assert!(s.pending.is_empty());
    }

    #[test]
    fn back_off_grows_and_is_capped() {
        let c = config();
        let mut s = State::default();
        s.apply(&c, &ev(Action::Queued, 1, ""), 0);
        let k = key("acme/app", 1);
        s.defer(&k, 100);
        assert_eq!(s.pending[&k].not_before, 110);
        for _ in 0..20 {
            s.defer(&k, 100);
        }
        assert_eq!(s.pending[&k].not_before, 1900);
        assert!(s.candidates(&c, 1000).is_empty());
    }

    #[test]
    fn a_job_nobody_picks_up_stops_being_launched() {
        let c = config();
        let mut s = State::default();
        s.apply(&c, &ev(Action::Queued, 1, ""), 0);
        let k = key("acme/app", 1);
        s.launched(&k, 100);
        s.launched(&k, 100);
        assert_eq!(s.pending[&k].not_before, 0);
        s.launched(&k, 100);
        assert_eq!(s.pending[&k].not_before, 160);
        for _ in 0..40 {
            s.launched(&k, 100);
        }
        assert_eq!(s.pending[&k].not_before, 1900);
    }

    #[test]
    fn a_job_that_waited_goes_before_newer_priority_jobs() {
        let c = config();
        let mut s = State::default();
        s.apply(&c, &ev(Action::Queued, 1, ""), 0);
        let mut e = ev(Action::Queued, 2, "");
        e.repo = "prio/app".into();
        s.apply(&c, &e, 5);
        let order = |now| {
            let list = s.candidates(&c, now);
            list.iter().map(|p| p.job_id).collect::<Vec<_>>()
        };
        assert_eq!(order(10), vec![2, 1]);
        assert_eq!(order(60), vec![1, 2]);
    }

    #[test]
    fn reads_the_queue_of_the_python_dispatcher() {
        let dir = std::env::temp_dir().join(format!("legacy-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("queue.json");
        std::fs::write(
            &path,
            r#"{"pending":[["acme/app",5,["self-2vcpu-ubuntu-2404","cli",2,false,"2026-12-22T00:00:00Z",1000.5]]],
               "finished":[["acme/app",4,900.1]],"launched":[],"pressure":{},"sync_wanted":null,
               "runners":[{"unit":"gh-job-cli-2c-00000001","repo":"acme/app","label":"self-2vcpu-ubuntu-2404",
                           "kind":"cli","vcpu":2,"heal":false,"id":9,"started":990.2,"busy":true,"job_id":3}]}"#,
        )
        .unwrap();
        let s = State::load(&path);
        assert_eq!(s.pending["acme/app#5"].first_seen, 1000);
        assert_eq!(s.finished["acme/app#4"], 900);
        let r = &s.runners["gh-job-cli-2c-00000001"];
        assert_eq!((r.runner_id, r.busy, r.started), (9, true, 990));
        s.save(&path).unwrap();
        assert_eq!(State::load(&path), s);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
