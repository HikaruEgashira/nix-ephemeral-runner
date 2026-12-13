//! The dispatcher's queue and its runners, persisted to `<runDir>/queue.json`
//! before SQS messages are acknowledged, so a restart loses nothing it acknowledged.
//!
//! A JIT runner is bound to a label, not to a job: a runner started for job A
//! may pick up job B of the same repository and label. A job therefore leaves
//! the queue only when GitHub reports it `in_progress` or `completed` (or the
//! broker answers 409), and the dispatcher starts a runner for a repository and
//! label only while queued jobs outnumber runners that have not picked one up.

use gh_runner_core::{Action, Config, JobEvent, Kind};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io::Write;
use std::path::Path;

/// How long a finished job is remembered, so a late `queued` does not requeue it.
pub const FINISHED_TTL: u64 = 3600;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Pending {
    pub repo: String,
    pub job_id: u64,
    pub label: String,
    pub branch: String,
    pub first_seen: u64,
    /// Not before this time (back-off after a failed launch).
    #[serde(default)]
    pub not_before: u64,
    #[serde(default)]
    pub attempts: u32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Runner {
    pub unit: String,
    pub repo: String,
    pub label: String,
    pub branch: String,
    pub kind: Kind,
    pub runner_id: u64,
    pub started: u64,
    pub cpus: Vec<u32>,
    #[serde(default)]
    pub busy: bool,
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

impl State {
    pub fn load(path: &Path) -> State {
        std::fs::read_to_string(path)
            .ok()
            .and_then(|text| serde_json::from_str::<State>(&text).ok())
            .filter(|s| s.version == 1)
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
                    not_before: 0,
                    attempts: 0,
                });
            }
            Action::InProgress | Action::Completed => {
                self.pending.remove(&k);
                self.finished.insert(k, now);
                if let Some(runner) = self.runners.get_mut(&event.runner_name) {
                    runner.busy = true;
                }
            }
        }
        self.finished
            .retain(|_, seen| now.saturating_sub(*seen) < FINISHED_TTL);
    }

    /// Queued jobs for which a new runner may start, oldest first within each
    /// priority: per repository and label, only as many as queued jobs exceed
    /// runners that have not picked up a job yet.
    pub fn candidates(&self, config: &Config, now: u64) -> Vec<Pending> {
        let mut idle: BTreeMap<(&str, &str), usize> = BTreeMap::new();
        for runner in self.runners.values().filter(|r| !r.busy) {
            *idle
                .entry((runner.repo.as_str(), runner.label.as_str()))
                .or_default() += 1;
        }
        let mut queued: Vec<&Pending> = self.pending.values().collect();
        queued.sort_by_key(|p| (config.priority(&p.repo), p.first_seen, p.job_id));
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

    pub fn defer(&mut self, k: &str, now: u64) {
        if let Some(p) = self.pending.get_mut(k) {
            p.attempts += 1;
            // 10 s, then doubling, capped at 30 minutes.
            let delay = 10u64
                .saturating_mul(1 << p.attempts.min(12).saturating_sub(1))
                .min(1800);
            p.not_before = now + delay;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::config;

    fn ev(action: Action, job: u64, runner: &str) -> JobEvent {
        JobEvent {
            action,
            repo: "acme/app".into(),
            job_id: job,
            label: "self-2vcpu-ubuntu-2404".into(),
            branch: "main".into(),
            runner_name: runner.into(),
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
    fn idle_runners_cover_queued_jobs_of_their_label() {
        let c = config();
        let mut s = State::default();
        s.apply(&c, &ev(Action::Queued, 1, ""), 10);
        s.apply(&c, &ev(Action::Queued, 2, ""), 11);
        s.runners.insert(
            "gh-job-cli-2c-00000001".into(),
            Runner {
                unit: "gh-job-cli-2c-00000001".into(),
                repo: "acme/app".into(),
                label: "self-2vcpu-ubuntu-2404".into(),
                branch: "main".into(),
                kind: Kind::Cli,
                runner_id: 7,
                started: 10,
                cpus: vec![],
                busy: false,
            },
        );
        let c1 = s.candidates(&c, 20);
        assert_eq!(c1.len(), 1);
        assert_eq!(c1[0].job_id, 2);
        // The runner picked up job 2 instead of job 1: job 1 still needs one.
        s.apply(&c, &ev(Action::InProgress, 2, "gh-job-cli-2c-00000001"), 21);
        let c2 = s.candidates(&c, 22);
        assert_eq!(c2.iter().map(|p| p.job_id).collect::<Vec<_>>(), vec![1]);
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
}
