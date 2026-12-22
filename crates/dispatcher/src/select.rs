//! One scheduling decision: which queued jobs get a runner now.

use crate::pool::{admit, branch_share, Hold, Refusal, Sample};
use crate::state::{key, Pending, Runner, State};
use gh_runner_core::{unit_name, Config, Kind};
use std::collections::BTreeSet;

/// While the oldest job that lacks room waits, smaller jobs may not eat into what it needs. After
/// `HOLD` seconds they may for `RELEASE` seconds, so one job that long-running jobs keep out does
/// not stop the whole host.
const HOLD: u64 = 120;
const RELEASE: u64 = 60;

#[derive(Clone, Debug, PartialEq)]
pub struct Head {
    pub key: String,
    pub since: u64,
}

pub struct Pick {
    pub job: Pending,
    pub runner: Runner,
}

#[derive(Default)]
pub struct Selection {
    pub picks: Vec<Pick>,
    /// Every job that was considered and refused.
    pub refused: Vec<(Pending, Refusal)>,
    /// Jobs kept back only to leave room for the head.
    pub held: usize,
}

/// Picks at most `limit` jobs. `skip` holds the jobs already tried in this round.
#[allow(clippy::too_many_arguments)]
pub fn select(
    config: &Config,
    state: &State,
    sample: &Sample,
    head: &mut Option<Head>,
    skip: &BTreeSet<String>,
    limit: usize,
    now: u64,
    mut random_id: impl FnMut() -> u32,
) -> Selection {
    let mut out = Selection::default();
    let mut runners: Vec<Runner> = state.runners.values().cloned().collect();
    let mut hold: Option<Hold> = None;
    let mut front = None;
    let waiting = state.candidates(config, now);
    for job in waiting.iter().cloned() {
        if out.picks.len() >= limit {
            break;
        }
        let k = key(&job.repo, job.job_id);
        let Some(size) = config.size(&job.label).filter(|_| !skip.contains(&k)) else {
            continue;
        };
        let light = size.shared && size.kind == Kind::Cli;
        if hold.is_some() && !light {
            out.held += 1;
            continue;
        }
        let refs: Vec<&Runner> = runners.iter().collect();
        let others = state.pending.values().any(|p| p.repo != job.repo);
        let decision = |hold: Hold| {
            branch_share(config, &refs, size, &job.repo, &job.branch, &waiting)?;
            admit(
                config,
                &refs,
                sample,
                size,
                &job.repo,
                &job.branch,
                others,
                hold,
                now,
            )
        };
        match decision(hold.unwrap_or_default()) {
            Ok(cpus) => {
                let runner = Runner {
                    unit: unit_name(&config.unit_prefix, size.kind, size.vcpu, random_id()),
                    repo: job.repo.clone(),
                    label: job.label.clone(),
                    branch: job.branch.clone(),
                    kind: size.kind,
                    runner_id: 0,
                    started: now,
                    cpus,
                    busy: false,
                    job_id: job.job_id,
                    polled: now,
                };
                runners.push(runner.clone());
                out.picks.push(Pick { job, runner });
            }
            Err(refusal) => {
                let aged = now.saturating_sub(job.first_seen) >= config.limits.head_wait_sec;
                if front.is_none() && aged && refusal.waits_for_room() && !state.runners.is_empty()
                {
                    let since = match head.as_ref() {
                        Some(h) if h.key == k => h.since,
                        _ => now,
                    };
                    if now.saturating_sub(since) % (HOLD + RELEASE) < HOLD {
                        hold = Some(Hold::of(size));
                    }
                    front = Some(Head { key: k, since });
                } else if hold.is_some() && decision(Hold::default()).is_ok() {
                    out.held += 1;
                    continue;
                }
                let stop = matches!(refusal, Refusal::Pressure(_) | Refusal::MemoryUnknown);
                out.refused.push((job, refusal));
                if stop {
                    break;
                }
            }
        }
    }
    // A round cut short by its limit or by pressure did not look at the head again: keep it.
    if front.is_some()
        || (out.picks.len() < limit
            && out
                .refused
                .iter()
                .all(|(_, r)| !matches!(r, Refusal::Pressure(_))))
    {
        *head = front;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::tests::ev;
    use crate::tests::config;
    use gh_runner_core::Action;

    fn calm(available: f64) -> Sample {
        Sample {
            mem_available_gib: Some(available),
            slice_gib: Some(2.0),
            ..Sample::default()
        }
    }

    fn queue(state: &mut State, job: u64, label: &str, at: u64) {
        let mut e = ev(Action::Queued, job, "");
        e.label = label.into();
        state.apply(&config(), &e, at);
    }

    fn run(state: &State, sample: &Sample, head: &mut Option<Head>, now: u64) -> Selection {
        let mut n = 0;
        select(
            &config(),
            state,
            sample,
            head,
            &BTreeSet::new(),
            16,
            now,
            || {
                n += 1;
                n
            },
        )
    }

    #[test]
    fn a_round_reserves_what_it_picked() {
        let mut s = State::default();
        for job in 1..=5 {
            queue(&mut s, job, "self-4vcpu-ubuntu-2404", 0);
        }
        let mut sample = calm(200.0);
        sample.slice_gib = None;
        let out = run(&s, &sample, &mut None, 10);
        // 16 CPUs: four dedicated 4-vCPU jobs, on distinct CPUs.
        let cpus: BTreeSet<u32> = out
            .picks
            .iter()
            .flat_map(|p| p.runner.cpus.clone())
            .collect();
        assert_eq!((out.picks.len(), cpus.len()), (4, 16));
        assert_eq!(out.refused[0].1, Refusal::Cpu);
    }

    #[test]
    fn the_oldest_job_keeps_its_room_for_a_while() {
        let mut s = State::default();
        let mut busy = crate::state::tests::idle("gh-job-cli-2c-000000aa", 99);
        busy.busy = true;
        s.runners.insert(busy.unit.clone(), busy);
        queue(&mut s, 1, "self-16vcpu-ubuntu-2404", 100);
        queue(&mut s, 2, "self-2vcpu-ubuntu-2404", 101);
        queue(&mut s, 3, "self-4vcpu-ubuntu-2404", 102);
        let sample = calm(40.0); // 28 GiB above the floor, 32 needed
        let mut head = None;
        // Young: the small jobs pass.
        assert_eq!(run(&s, &sample, &mut head, 110).picks.len(), 2);
        assert_eq!(head, None);
        // After head_wait_sec nothing takes what the head needs.
        let out = run(&s, &sample, &mut head, 170);
        assert_eq!((out.picks.len(), out.held), (0, 2));
        assert_eq!(head.as_ref().unwrap().since, 170);
        // Later the others get a turn, then the head is protected again.
        assert_eq!(run(&s, &sample, &mut head, 170 + 121).picks.len(), 2);
        assert_eq!(run(&s, &sample, &mut head, 170 + 181).picks.len(), 0);
        // With room, the head starts first and is forgotten.
        let out = run(&s, &calm(60.0), &mut head, 500);
        assert_eq!(out.picks[0].job.job_id, 1);
    }

    /// The group `renovate/` of the example host, whose share is 8 of 16 vCPUs, with memory to spare.
    fn round(s: &State, c: &Config, budget: f64) -> Selection {
        let mut c = c.clone();
        c.memory.budget_gib = budget;
        let sample = Sample {
            mem_available_gib: Some(1000.0),
            ..Sample::default()
        };
        let mut n = 0;
        select(&c, s, &sample, &mut None, &BTreeSet::new(), 64, 200, || {
            n += 1;
            n
        })
    }

    fn queue_for(s: &mut State, job: u64, repo: &str, branch: &str, label: &str, at: u64) {
        let mut e = ev(Action::Queued, job, "");
        e.repo = repo.into();
        e.branch = branch.into();
        e.label = label.into();
        s.apply(&config(), &e, at);
    }

    fn flood(repo: &str, label: &str) -> State {
        let mut s = State::default();
        for job in 1..=40 {
            queue_for(&mut s, job, repo, "renovate/x", label, 0);
        }
        s
    }

    #[test]
    fn a_branch_group_without_competition_uses_the_host() {
        let c = config();
        // (label, jobs in the share, jobs the host's own limits admit)
        for (label, share, all, limit) in [
            ("self-2vcpu-ubuntu-2404", 4, 32, Refusal::KindLimit),
            ("self-4vcpu-ubuntu-2404-agent", 2, 20, Refusal::KindLimit),
            ("self-4vcpu-ubuntu-2404", 2, 4, Refusal::Cpu),
        ] {
            let mut s = flood("prio/app", label);
            let out = round(&s, &c, 100.0);
            assert_eq!(out.picks.len(), all, "{label}");
            assert_eq!(out.refused[0].1, limit, "{label}");
            // A job outside the group that is backing off does not leave the host idle.
            queue_for(&mut s, 99, "acme/other", "main", label, 0);
            s.pending.get_mut("acme/other#99").unwrap().not_before = 1000;
            assert_eq!(round(&s, &c, 100.0).picks.len(), all, "{label}");
            s.pending.get_mut("acme/other#99").unwrap().not_before = 0;
            let out = round(&s, &c, 100.0);
            assert_eq!(out.picks.len(), share + 1, "{label}");
        }
    }

    #[test]
    fn a_job_outside_the_group_starts_once_the_group_is_at_its_share() {
        let c = config();
        // Older than head_wait_sec, the group's jobs come first in every case.
        for repo in ["acme/app", "prio/app"] {
            for (label, share, budget) in [
                ("self-2vcpu-ubuntu-2404", 4, 5.0),
                ("self-2vcpu-ubuntu-2404-agent", 4, 10.0),
                ("self-4vcpu-ubuntu-2404-agent", 2, 6.0),
                ("self-4vcpu-ubuntu-2404", 2, 12.0),
            ] {
                // Another repository, and another branch of the same one. The budget has room for the
                // share and one more job.
                for (other, branch) in [("acme/other", "main"), (repo, "main")] {
                    let mut s = flood(repo, label);
                    queue_for(&mut s, 99, other, branch, label, 190);
                    let out = round(&s, &c, budget);
                    let started: Vec<u64> = out.picks.iter().map(|p| p.job.job_id).collect();
                    assert_eq!(started.len(), share + 1, "{repo} {label} {other}");
                    assert_eq!(started[share], 99, "{repo} {label} {other}");
                    // Without the group limit, only `repoCpuShare` of a non-priority repository helps, and only
                    // for dedicated sizes and another repository.
                    if (repo, label, other) == ("acme/app", "self-4vcpu-ubuntu-2404", "acme/other")
                    {
                        continue;
                    }
                    let mut free = c.clone();
                    free.branch_shares.clear();
                    let out = round(&s, &free, budget);
                    assert!(out.picks.iter().all(|p| p.job.job_id != 99));
                }
            }
        }
    }

    #[test]
    fn a_group_above_its_share_starts_nothing_and_keeps_no_room() {
        let c = config();
        let mut s = State::default();
        for i in 0..10 {
            let mut r = crate::state::tests::idle(&format!("gh-job-cli-2c-{i:08x}"), 100 + i);
            r.branch = "renovate/x".into();
            r.busy = true;
            s.runners.insert(r.unit.clone(), r);
        }
        let big = "self-16vcpu-ubuntu-2404";
        queue_for(&mut s, 1, "acme/app", "renovate/x", big, 0);
        let light = "self-2vcpu-ubuntu-2404";
        queue_for(&mut s, 2, "acme/other", "main", light, 190);
        let out = round(&s, &c, 12.0);
        assert_eq!((out.picks.len(), out.held), (1, 0));
        assert_eq!(out.picks[0].job.job_id, 2);
        assert_eq!(out.refused[0].1, Refusal::BranchShare);
    }

    #[test]
    fn a_job_larger_than_the_share_starts_when_the_group_holds_nothing() {
        let c = config();
        let mut s = State::default();
        let big = "self-16vcpu-ubuntu-2404";
        queue_for(&mut s, 1, "prio/app", "renovate/x", big, 0);
        let light = "self-2vcpu-ubuntu-2404";
        queue_for(&mut s, 2, "prio/app", "renovate/y", light, 0);
        queue_for(&mut s, 3, "acme/other", "main", light, 190);
        let out = round(&s, &c, 44.0);
        let started: Vec<u64> = out.picks.iter().map(|p| p.job.job_id).collect();
        assert_eq!(started, vec![1, 3]);
    }

    #[test]
    fn pressure_stops_the_round_and_keeps_the_head() {
        let mut s = State::default();
        queue(&mut s, 1, "self-2vcpu-ubuntu-2404", 0);
        queue(&mut s, 2, "self-2vcpu-ubuntu-2404", 0);
        let mut sample = calm(50.0);
        sample.io_full_avg10 = Some(9.0);
        let before = Some(Head {
            key: "acme/app#1".into(),
            since: 5,
        });
        let mut head = before.clone();
        let out = run(&s, &sample, &mut head, 100);
        assert_eq!((out.picks.len(), out.refused.len()), (0, 1));
        assert_eq!(head, before);
    }
}
