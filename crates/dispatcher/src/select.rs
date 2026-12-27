//! One scheduling decision: which queued jobs get a runner now.

use crate::metrics::{block, HEAD};
use crate::pool::{admit, branch_share, Hold, Refusal, Sample};
use crate::state::{key, Pending, Runner, State};
use gh_runner_core::{unit_name, Config, Kind};
use std::collections::{BTreeMap, BTreeSet};

/// While the oldest job that lacks room waits, smaller jobs may not eat into what it needs. After
/// `HOLD` seconds they may for `RELEASE` seconds, so one job that long-running jobs keep out does
/// not stop the whole host.
const HOLD: u64 = 120;
const RELEASE: u64 = 60;

/// While IO pressure is at or above its ceiling but falls, `IO_STARTS` jobs may start every
/// `IO_INTERVAL` seconds.
const IO_INTERVAL: u64 = 4;
const IO_STARTS: usize = 1;
/// The kernel updates `avg10` every two seconds: a value that stays longer than this has levelled off.
const IO_FLAT: u64 = 4;
/// Readings further apart say nothing about the trend between them.
const IO_GAP: u64 = 10;

/// How IO pressure (`full avg10`) moved over the readings so far. Times are in seconds.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct IoTrend {
    value: f64,
    /// Time since the value last fell.
    flat: u64,
    /// Time the value has been falling, counted anew after a paced start. `None` when it is not.
    falling: Option<u64>,
}

/// Judges one reading of IO pressure, `elapsed` seconds after the one that gave `before`. Returns
/// the new trend and how many jobs may start now, `None` for no limit.
pub fn pace_io(
    before: Option<IoTrend>,
    value: f64,
    max: f64,
    elapsed: u64,
) -> (IoTrend, Option<usize>) {
    let (flat, falling) = match before.filter(|_| elapsed <= IO_GAP) {
        Some(b) if value < b.value => (0, Some(b.falling.map_or(0, |s| s + elapsed))),
        Some(b) if value == b.value => {
            let flat = b.flat + elapsed;
            let falling = b.falling.filter(|_| flat <= IO_FLAT);
            (flat, falling.map(|s| s + elapsed))
        }
        _ => (0, None),
    };
    let trend = IoTrend {
        value,
        flat,
        falling,
    };
    let starts = if value < max {
        None
    } else if falling.is_some_and(|s| s >= IO_INTERVAL) {
        Some(IO_STARTS)
    } else {
        Some(0)
    };
    (trend, starts)
}

/// The IO trend between scheduling decisions.
#[derive(Clone, Debug, Default)]
pub struct IoPace {
    at: u64,
    trend: Option<IoTrend>,
}

impl IoPace {
    fn read(&mut self, value: Option<f64>, max: f64, now: u64) -> Option<usize> {
        // A clock that went backwards leaves the trend unknown.
        let elapsed = now.checked_sub(self.at);
        self.at = now;
        let Some(value) = value else {
            self.trend = None;
            return None;
        };
        let before = self.trend.filter(|_| elapsed.is_some());
        let (trend, starts) = pace_io(before, value, max, elapsed.unwrap_or(0));
        self.trend = Some(trend);
        starts
    }

    /// Paced jobs start now: the next ones wait a whole interval.
    fn started(&mut self) {
        if let Some(falling) = self.trend.as_mut().and_then(|t| t.falling.as_mut()) {
            *falling = 0;
        }
    }
}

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
    /// Why each job waits, by `key`: every refused and held job, and those not looked at because
    /// the state of the host, which concerns every job, ended the round.
    pub reasons: BTreeMap<String, &'static str>,
}

/// Picks at most `limit` jobs. `skip` holds the jobs already tried in this round.
#[allow(clippy::too_many_arguments)]
pub fn select(
    config: &Config,
    state: &State,
    sample: &Sample,
    head: &mut Option<Head>,
    io: &mut IoPace,
    skip: &BTreeSet<String>,
    limit: usize,
    now: u64,
    mut random_id: impl FnMut() -> u32,
) -> Selection {
    let mut out = Selection::default();
    let mut runners: Vec<Runner> = state.runners.values().cloned().collect();
    let mut hold: Option<Hold> = None;
    let mut front = None;
    let io_starts = io.read(sample.io_full_avg10, config.pressure.io_full_avg10_max, now);
    // What a paced start is judged by: everything but the IO pressure.
    let paced = Sample {
        io_full_avg10: None,
        ..sample.clone()
    };
    let waiting = state.candidates(config, now);
    for (i, job) in waiting.iter().cloned().enumerate() {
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
            out.reasons.insert(k, HEAD);
            continue;
        }
        let sample = match io_starts {
            Some(n) if out.picks.len() < n => &paced,
            _ => sample,
        };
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
                    assigned_job_id: None,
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
                    front = Some(Head {
                        key: k.clone(),
                        since,
                    });
                } else if hold.is_some() && decision(Hold::default()).is_ok() {
                    out.held += 1;
                    out.reasons.insert(k, HEAD);
                    continue;
                }
                let stop = matches!(refusal, Refusal::Pressure(_) | Refusal::MemoryUnknown);
                let reason = block(&refusal);
                out.reasons.insert(k, reason);
                out.refused.push((job, refusal));
                if stop {
                    let behind = waiting[i + 1..].iter().map(|p| key(&p.repo, p.job_id));
                    let behind = behind.filter(|k| !skip.contains(k));
                    out.reasons.extend(behind.map(|k| (k, reason)));
                    break;
                }
            }
        }
    }
    if io_starts.is_some() && !out.picks.is_empty() {
        io.started();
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
        run_paced(state, sample, head, &mut IoPace::default(), now)
    }

    fn run_paced(
        state: &State,
        sample: &Sample,
        head: &mut Option<Head>,
        io: &mut IoPace,
        now: u64,
    ) -> Selection {
        let mut n = 0;
        select(
            &config(),
            state,
            sample,
            head,
            io,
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
        let reasons: Vec<_> = out.reasons.iter().map(|(k, r)| (k.as_str(), *r)).collect();
        assert_eq!(
            reasons,
            [
                ("acme/app#1", "blockFloorMs"),
                ("acme/app#2", HEAD),
                ("acme/app#3", HEAD)
            ]
        );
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
        select(
            &c,
            s,
            &sample,
            &mut None,
            &mut IoPace::default(),
            &BTreeSet::new(),
            64,
            200,
            || {
                n += 1;
                n
            },
        )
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
    fn a_job_at_its_memory_limit_does_not_block_other_repos_with_room() {
        let mut s = State::default();
        let unit = "gh-job-agent-4c-000000aa";
        let mut agent = crate::state::tests::idle(unit, 99);
        agent.busy = true;
        agent.kind = Kind::Agent;
        agent.label = "self-4vcpu-ubuntu-2404-agent".into();
        s.runners.insert(unit.into(), agent);
        for id in 1..=2 {
            queue_for(
                &mut s,
                id,
                "acme/other",
                "main",
                "self-2vcpu-ubuntu-2404",
                999,
            );
        }
        let mut sample = calm(35.0);
        sample.slice_gib = Some(22.0);
        sample.memory_full_avg10 = Some(5.0);
        let round = |sample: &Sample| run(&s, sample, &mut None, 1000);
        assert_eq!(round(&sample).refused[0].1, Refusal::Pressure("memory"));
        sample.memory_stalls.insert(
            unit.into(),
            crate::pool::MemoryStall {
                limit_bytes: 6 << 30,
                max_events: 42,
                some_avg10: 80.0,
                some_total_us: 50000000,
            },
        );
        assert_eq!(round(&sample).picks.len(), 2);
        sample.mem_available_gib = Some(13.0);
        assert_eq!(round(&sample).picks.len(), 1);
        sample.mem_available_gib = Some(12.5);
        assert_eq!(round(&sample).refused[0].1, Refusal::Floor);
        sample.mem_available_gib = Some(10.0);
        assert_eq!(round(&sample).refused[0].1, Refusal::Pressure("memory"));
        sample.mem_available_gib = None;
        assert!(round(&sample).picks.is_empty());
        sample.mem_available_gib = Some(35.0);
        sample.slice_gib = Some(40.0);
        assert_eq!(round(&sample).refused[0].1, Refusal::Slice);
        sample.slice_gib = None;
        assert!(round(&sample).picks.is_empty());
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
        // The pressure keeps the job behind the refused one waiting too.
        let reasons: Vec<_> = out.reasons.into_iter().collect();
        assert_eq!(
            reasons,
            [
                ("acme/app#1".to_string(), "blockIoMs"),
                ("acme/app#2".to_string(), "blockIoMs")
            ]
        );
    }

    /// The starts `pace_io` allows for one reading per second, each allowance being used.
    fn paced(values: &[f64]) -> Vec<Option<usize>> {
        let mut io = IoPace::default();
        let mut starts = Vec::new();
        for (now, value) in (100..).zip(values) {
            starts.push(io.read(Some(*value), 5.0, now));
            if starts.last().unwrap().is_some_and(|n| n > 0) {
                io.started();
            }
        }
        starts
    }

    #[test]
    fn rising_or_level_io_pressure_starts_nothing() {
        let rising: Vec<f64> = (0..20).map(|i| 6.0 + f64::from(i)).collect();
        assert!(paced(&rising).iter().all(|s| *s == Some(0)));
        assert!(paced(&[20.0; 20]).iter().all(|s| *s == Some(0)));
        // The ceiling itself counts as pressure.
        assert_eq!(paced(&[5.0]), [Some(0)]);
    }

    #[test]
    fn falling_io_pressure_starts_a_few_jobs_per_interval() {
        // The kernel updates the value every two seconds.
        let falling: Vec<f64> = (0..15).map(|i| 60.0 - f64::from(i / 2)).collect();
        let starts = paced(&falling);
        let at: Vec<usize> = (0..15).filter(|i| starts[*i] != Some(0)).collect();
        // It falls first at 2.
        assert_eq!(at, [6, 10, 14]);
        assert!(at.iter().all(|i| starts[*i] == Some(IO_STARTS)));
    }

    #[test]
    fn io_pressure_that_rises_or_levels_off_stops_the_pace() {
        let trend = |falling| IoTrend {
            value: 30.0,
            flat: 0,
            falling,
        };
        let falling = Some(trend(Some(3)));
        assert_eq!(pace_io(falling, 29.0, 5.0, 1).1, Some(IO_STARTS));
        assert_eq!(pace_io(falling, 30.0, 5.0, 1).1, Some(IO_STARTS));
        // After a rise, a whole interval of falling is needed again.
        let (risen, starts) = pace_io(falling, 31.0, 5.0, 1);
        assert_eq!((risen.falling, starts), (None, Some(0)));
        assert_eq!(pace_io(Some(risen), 30.0, 5.0, 1).1, Some(0));
        // Level for too long, or not looked at for too long.
        assert_eq!(pace_io(falling, 30.0, 5.0, IO_FLAT + 1).1, Some(0));
        assert_eq!(pace_io(falling, 29.0, 5.0, IO_GAP).1, Some(IO_STARTS));
        assert_eq!(pace_io(falling, 29.0, 5.0, IO_GAP + 1).1, Some(0));
    }

    #[test]
    fn a_clock_that_goes_backwards_forgets_the_io_trend() {
        let mut io = IoPace::default();
        for (now, value) in [(100, 30.0), (101, 29.0), (104, 28.0)] {
            assert_eq!(io.read(Some(value), 5.0, now), Some(0));
        }
        assert_eq!(io.read(Some(27.0), 5.0, 90), Some(0));
        assert_eq!(io.trend.unwrap().falling, None);
    }

    #[test]
    fn low_io_pressure_does_not_limit_starts() {
        assert_eq!(paced(&[4.9, 1.0, 4.9]), [None; 3]);
        let mut s = State::default();
        for job in 1..=3 {
            queue(&mut s, job, "self-2vcpu-ubuntu-2404", 0);
        }
        let mut sample = calm(50.0);
        sample.io_full_avg10 = Some(4.9);
        assert_eq!(run(&s, &sample, &mut None, 100).picks.len(), 3);
    }

    #[test]
    fn a_round_under_cpu_pressure_starts_no_more_than_the_idle_cpus() {
        let mut s = State::default();
        for job in 1..=5 {
            queue(&mut s, job, "self-2vcpu-ubuntu-2404", 0);
        }
        let mut sample = calm(50.0);
        sample.cpu_some_avg10 = Some(95.0);
        sample.cpu_idle = Some(crate::pool::CpuIdle {
            cpus: 7.0,
            since: 90,
        });
        let out = run(&s, &sample, &mut None, 100);
        assert_eq!(out.picks.len(), 3);
        assert_eq!(out.refused.len(), 1);
        assert_eq!(out.refused[0].1, Refusal::Pressure("cpu"));
        assert_eq!(out.reasons.len(), 2);
    }

    #[test]
    fn a_paced_round_starts_its_share_and_reports_io_for_the_rest() {
        let mut s = State::default();
        for job in 1..=3 {
            queue(&mut s, job, "self-2vcpu-ubuntu-2404", 0);
        }
        let mut sample = calm(50.0);
        let mut io = IoPace::default();
        let mut round = |io_full: f64, cpu: f64, now| {
            sample.io_full_avg10 = Some(io_full);
            sample.cpu_some_avg10 = Some(cpu);
            let out = run_paced(&s, &sample, &mut None, &mut io, now);
            let blocks: Vec<_> = out
                .refused
                .iter()
                .map(|(_, r)| crate::metrics::block(r))
                .collect();
            (out.picks.len(), blocks)
        };
        assert_eq!(round(40.0, 0.0, 100), (0, vec!["blockIoMs"]));
        assert_eq!(round(38.0, 0.0, 102), (0, vec!["blockIoMs"]));
        assert_eq!(round(36.0, 0.0, 104), (0, vec!["blockIoMs"]));
        // Other pressure still refuses, and does not use up the turn.
        assert_eq!(round(34.0, 90.0, 106), (0, vec!["blockCpuMs"]));
        assert_eq!(round(34.0, 0.0, 106), (IO_STARTS, vec!["blockIoMs"]));
        // The next batch of the same scheduling round waits.
        assert_eq!(round(34.0, 0.0, 106), (0, vec!["blockIoMs"]));
        assert_eq!(round(32.0, 0.0, 108), (0, vec!["blockIoMs"]));
        assert_eq!(round(30.0, 0.0, 110), (IO_STARTS, vec!["blockIoMs"]));
        assert_eq!(round(33.0, 0.0, 114), (0, vec!["blockIoMs"]));
        assert_eq!(round(4.0, 0.0, 116), (3, vec![]));
    }
}
