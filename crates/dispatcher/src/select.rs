//! One scheduling decision: which queued jobs get a runner now.

use crate::pool::{admit, Hold, Refusal, Sample};
use crate::state::{key, Pending, Runner, State};
use gh_runner_core::{unit_name, Config, Kind};
use std::collections::BTreeSet;

/// While the oldest job that lacks room waits, smaller jobs may not eat into what it needs. After
/// `HOLD` seconds they may for `RELEASE` seconds, so one job that long-running jobs keep out does
/// not stop the whole host.
const HOLD: u64 = 240;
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
    for job in state.candidates(config, now) {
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
        assert_eq!(run(&s, &sample, &mut head, 170 + 241).picks.len(), 2);
        assert_eq!(run(&s, &sample, &mut head, 170 + 301).picks.len(), 0);
        // With room, the head starts first and is forgotten.
        let out = run(&s, &calm(60.0), &mut head, 500);
        assert_eq!(out.picks[0].job.job_id, 1);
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
