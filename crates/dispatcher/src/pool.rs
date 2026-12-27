//! Admission: whether one more unit fits, from the configured budget and live
//! host measurements (`/proc/meminfo`, PSI). The numbers come from the config
//! that Nix renders; this module only compares them.

use crate::state::{Pending, Runner};
use gh_runner_core::{Config, Kind, Size};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Sample {
    /// `MemAvailable` in GiB, `None` when it could not be read.
    pub mem_available_gib: Option<f64>,
    pub cpu_some_avg10: Option<f64>,
    /// How idle the job CPUs were lately, `None` without two readings close enough together.
    pub cpu_idle: Option<CpuIdle>,
    pub memory_full_avg10: Option<f64>,
    pub io_full_avg10: Option<f64>,
    /// Working set of the runner slice, `None` before its first unit.
    pub slice_gib: Option<f64>,
    /// Working set per unit; units that could not be read are absent.
    pub units_gib: BTreeMap<String, f64>,
    /// Units with current memory stalls and local MemoryMax hits.
    pub memory_stalls: BTreeMap<String, MemoryStall>,
}

/// Idle time of the job CPUs since `since` (Unix seconds), in whole CPUs' worth.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CpuIdle {
    pub cpus: f64,
    pub since: u64,
}

/// Idle and total time of each CPU since boot, in ticks, as read at `at` (Unix seconds).
#[derive(Clone, Debug, PartialEq)]
struct CpuTimes {
    at: u64,
    cpus: BTreeMap<u32, (u64, u64)>,
}

/// Shortest and longest time over which idle CPUs are measured. The longest covers one empty
/// long poll of the queue (20 s) between two readings.
const IDLE_MIN: u64 = 5;
const IDLE_MAX: u64 = 30;

/// The last readings of `/proc/stat`. `older` is at least `IDLE_MIN` before `newer`, so a reading
/// can be compared with one of them however often the host is read.
#[derive(Clone, Debug, Default)]
pub struct IdleMeter {
    older: Option<CpuTimes>,
    newer: Option<CpuTimes>,
}

impl IdleMeter {
    pub fn read(&mut self, stat: Option<&str>, cpus: &[u32], now: u64) -> Option<CpuIdle> {
        let current = CpuTimes {
            at: now,
            cpus: cpu_times(stat?),
        };
        // The latest reading that is old enough; a clock that went backwards fits none.
        let far = |t: &&CpuTimes| now.checked_sub(t.at).is_some_and(|age| age >= IDLE_MIN);
        let base = [&self.newer, &self.older]
            .into_iter()
            .flatten()
            .find(far)
            .cloned();
        let turn = self
            .newer
            .as_ref()
            .is_none_or(|t| now.checked_sub(t.at).is_none_or(|age| age >= IDLE_MIN));
        if turn {
            self.older = self.newer.replace(current.clone());
        }
        let base = base.filter(|t| now - t.at <= IDLE_MAX)?;
        let mut idle = 0.0;
        for cpu in cpus {
            let (before, after) = (base.cpus.get(cpu)?, current.cpus.get(cpu)?);
            let total = after.1.checked_sub(before.1).filter(|t| *t > 0)?;
            // `iowait` may go down.
            idle += after.0.saturating_sub(before.0).min(total) as f64 / total as f64;
        }
        Some(CpuIdle {
            cpus: idle,
            since: base.at,
        })
    }
}

/// Idle (with `iowait`) and total ticks per CPU. `guest` time is already part of `user`.
fn cpu_times(stat: &str) -> BTreeMap<u32, (u64, u64)> {
    stat.lines()
        .filter_map(|line| {
            let mut fields = line.strip_prefix("cpu")?.split(' ');
            let cpu = fields.next()?.parse().ok()?;
            let ticks: Vec<u64> = fields.take(8).map_while(|v| v.parse().ok()).collect();
            (ticks.len() == 8).then(|| (cpu, (ticks[3] + ticks[4], ticks.iter().sum())))
        })
        .collect()
}

#[derive(Clone, Debug, PartialEq)]
pub struct MemoryStall {
    pub limit_bytes: u64,
    pub max_events: u64,
    pub some_avg10: f64,
    pub some_total_us: u64,
}

impl MemoryStall {
    fn parse(events: &str, pressure: &str, limit: &str, threshold: f64) -> Option<Self> {
        let max_events = events
            .lines()
            .find_map(|l| l.strip_prefix("max "))?
            .parse()
            .ok()?;
        let some_avg10 = psi_avg10(pressure, "some")?;
        if max_events == 0 || !(some_avg10 >= threshold && some_avg10 > 0.0) {
            return None;
        }
        let some_total_us = psi_field(pressure, "some", "total=")?.parse().ok()?;
        Some(Self {
            limit_bytes: limit.trim().parse().ok()?,
            max_events,
            some_avg10,
            some_total_us,
        })
    }

    fn read(cgroup: &Path, threshold: f64) -> Option<Self> {
        let read = |name: &str| std::fs::read_to_string(cgroup.join(name)).ok();
        // A limit inside the delegated container is not the unit's MemoryMax.
        let events = read("memory.events.local")?;
        if events.lines().any(|line| line == "max 0") {
            return None;
        }
        Self::parse(
            &events,
            &read("memory.pressure")?,
            &read("memory.max")?,
            threshold,
        )
    }
}

/// `memory.current` without clean, inactive page cache. The kernel reclaims that cache before a job
/// runs short, and most of it is left by jobs that have ended: counted as use, it kept a host with
/// 48 GiB available from starting anything.
pub fn working_set_gib(current: &str, stat: &str) -> Option<f64> {
    let current: f64 = current.trim().parse().ok()?;
    let field = |name: &str| -> f64 {
        stat.lines()
            .find_map(|l| l.strip_prefix(name)?.strip_prefix(' '))
            .and_then(|v| v.trim().parse().ok())
            .unwrap_or(0.0)
    };
    let clean = (field("inactive_file") - field("file_dirty") - field("file_writeback")).max(0.0);
    Some((current - clean).max(0.0) / f64::from(1 << 30))
}

fn read_working_set(cgroup: &Path) -> Option<f64> {
    let read = |name: &str| std::fs::read_to_string(cgroup.join(name)).ok();
    working_set_gib(&read("memory.current")?, &read("memory.stat")?)
}

/// `avg10` of the `some` or `full` line of a PSI file.
pub fn psi_avg10(text: &str, line: &str) -> Option<f64> {
    psi_field(text, line, "avg10=")?.parse().ok()
}

fn psi_field<'a>(text: &'a str, line: &str, prefix: &str) -> Option<&'a str> {
    text.lines()
        .find(|l| l.starts_with(line))?
        .split_whitespace()
        .find_map(|field| field.strip_prefix(prefix))
}

pub fn mem_available_gib(meminfo: &str) -> Option<f64> {
    let kib: f64 = meminfo
        .lines()
        .find(|l| l.starts_with("MemAvailable:"))?
        .split_whitespace()
        .nth(1)?
        .parse()
        .ok()?;
    Some(kib / (1024.0 * 1024.0))
}

impl Sample {
    pub fn read(
        config: &Config,
        runners: &BTreeMap<String, Runner>,
        meter: &mut IdleMeter,
        now: u64,
    ) -> Sample {
        let slice = Path::new("/sys/fs/cgroup").join(&config.slice);
        let read = |path: &str| std::fs::read_to_string(path).ok();
        let mut sample = Sample {
            mem_available_gib: read("/proc/meminfo").as_deref().and_then(mem_available_gib),
            cpu_some_avg10: read("/proc/pressure/cpu")
                .as_deref()
                .and_then(|t| psi_avg10(t, "some")),
            cpu_idle: meter.read(read("/proc/stat").as_deref(), &config.cpus, now),
            memory_full_avg10: read("/proc/pressure/memory")
                .as_deref()
                .and_then(|t| psi_avg10(t, "full")),
            io_full_avg10: read("/proc/pressure/io")
                .as_deref()
                .and_then(|t| psi_avg10(t, "full")),
            slice_gib: read_working_set(&slice),
            ..Sample::default()
        };
        for unit in runners.keys() {
            let cgroup = slice.join(format!("{unit}.service"));
            if let Some(used) = read_working_set(&cgroup) {
                sample.units_gib.insert(unit.clone(), used);
            }
            if let Some(stall) = MemoryStall::read(&cgroup, config.pressure.memory_full_avg10_max) {
                sample.memory_stalls.insert(unit.clone(), stall);
            }
        }
        sample
    }
}

#[derive(Debug, PartialEq)]
pub enum Refusal {
    Pressure(&'static str),
    MemoryUnknown,
    Floor,
    Budget,
    /// The slice's working set plus the expected growth would pass its `MemoryHigh`.
    Slice,
    Cpu,
    KindLimit,
    BranchCap,
    /// The branch group holds its share and jobs outside it wait.
    BranchShare,
    RepoShare,
}

impl Refusal {
    /// The host lacks room that other jobs will give back, so the job keeps its place in front.
    pub fn waits_for_room(&self) -> bool {
        matches!(
            self,
            Refusal::Floor | Refusal::Budget | Refusal::Slice | Refusal::Cpu
        )
    }
}

/// Room kept free for the oldest job that did not fit.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Hold {
    pub reserve: f64,
    pub growth: f64,
}

impl Hold {
    pub fn of(size: &Size) -> Hold {
        Hold {
            reserve: size.reserve_gib,
            growth: size.growth_gib,
        }
    }
}

pub fn size_of<'a>(config: &'a Config, runner: &Runner) -> Option<&'a Size> {
    config
        .size(&runner.label)
        .or_else(|| config.size_of_unit(&runner.unit))
}

/// Shared 2-vCPU jobs are light and take CPUs together; agents use the whole pool.
fn shares_cpus(size: &Size) -> bool {
    size.shared || size.kind == Kind::Agent
}

/// What a running unit still adds to memory: the part of its growth it does not use yet while it
/// warms up, nothing after.
fn warm_increment(config: &Config, runner: &Runner, sample: &Sample, now: u64) -> f64 {
    let Some(size) = size_of(config, runner) else {
        return 0.0;
    };
    let window = if size.shared && size.kind == Kind::Cli {
        config.memory.shared_warmup_sec
    } else {
        config.memory.warmup_sec
    };
    if now.saturating_sub(runner.started) >= window {
        return 0.0;
    }
    let used = sample.units_gib.get(&runner.unit).copied().unwrap_or(0.0);
    (size.growth_gib - used).max(0.0)
}

pub fn warming_gib(config: &Config, runners: &[&Runner], sample: &Sample, now: u64) -> f64 {
    runners
        .iter()
        .map(|r| warm_increment(config, r, sample, now))
        .sum()
}

pub fn reserved_gib(config: &Config, runners: &[&Runner]) -> f64 {
    runners
        .iter()
        .filter_map(|r| size_of(config, r))
        .map(|s| s.reserve_gib)
        .sum()
}

/// CPUs for a unit. A shared CLI job gets the least loaded aligned group (so `nproc` is its label's
/// size), an agent the whole pool, and a dedicated size the most compact free group.
fn place(config: &Config, runners: &[&Runner], size: &Size) -> Option<Vec<u32>> {
    let n = size.vcpu as usize;
    if size.kind == Kind::Agent {
        return Some(config.cpus.clone());
    }
    let mut load: BTreeMap<u32, u32> = BTreeMap::new();
    let mut taken: BTreeSet<u32> = BTreeSet::new();
    for runner in runners {
        match size_of(config, runner) {
            Some(s) if s.kind == Kind::Agent => {}
            Some(s) if shares_cpus(s) => {
                for cpu in &runner.cpus {
                    *load.entry(*cpu).or_default() += 1;
                }
            }
            _ => taken.extend(&runner.cpus),
        }
    }
    let weight = |group: &[u32]| -> u32 {
        group
            .iter()
            .map(|c| load.get(c).copied().unwrap_or(0))
            .sum()
    };
    if size.shared {
        return config
            .cpus
            .chunks_exact(n)
            .min_by_key(|g| {
                let dedicated = g.iter().filter(|c| taken.contains(c)).count() as u32;
                weight(g) + dedicated
            })
            .map(<[u32]>::to_vec);
    }
    let free: Vec<u32> = config
        .cpus
        .iter()
        .copied()
        .filter(|c| !taken.contains(c))
        .collect();
    free.windows(n)
        .min_by_key(|g| (g[n - 1] - g[0], weight(g)))
        .map(<[u32]>::to_vec)
}

fn in_group(repos: &[String], prefix: &str, repo: &str, branch: &str) -> bool {
    repos.iter().any(|r| r == repo) && !prefix.is_empty() && branch.starts_with(prefix)
}

/// Keeps a branch group to its share while a job outside it is in `waiting` (the jobs that need a
/// runner now). All sizes count with their label's vCPUs, in priority repositories too. A group
/// that holds nothing may start one job of any size, so a job larger than the share is not starved.
/// Checked before the room for a job, so a group at its share never keeps room free for itself.
pub fn branch_share(
    config: &Config,
    runners: &[&Runner],
    size: &Size,
    repo: &str,
    branch: &str,
    waiting: &[Pending],
) -> Result<(), Refusal> {
    for group in &config.branch_shares {
        let member =
            |repo: &str, branch: &str| in_group(&group.repos, &group.branch_prefix, repo, branch);
        if !member(repo, branch) || waiting.iter().all(|p| member(&p.repo, &p.branch)) {
            continue;
        }
        let held: u32 = runners
            .iter()
            .filter(|r| member(&r.repo, &r.branch))
            .filter_map(|r| size_of(config, r))
            .map(|s| s.vcpu)
            .sum();
        let share = (config.cpus.len() as f64 * group.cpu_share).floor() as u32;
        if held > 0 && held + size.vcpu > share {
            return Err(Refusal::BranchShare);
        }
    }
    Ok(())
}

/// Whether the job CPUs had a unit's vCPUs idle lately, after all units started since then took
/// theirs. Host CPU pressure alone does not say so: the kernel leaves idle CPUs out of the average,
/// so one job with more threads than its pinned CPUs or its quota raises it on an idle host.
fn has_idle_cpus(config: &Config, runners: &[&Runner], sample: &Sample, size: &Size) -> bool {
    sample.cpu_idle.is_some_and(|idle| {
        let recent: u32 = runners
            .iter()
            .filter(|r| r.started >= idle.since)
            .map(|r| size_of(config, r).map_or(r.cpus.len() as u32, |s| s.vcpu))
            .sum();
        idle.cpus >= f64::from(recent + size.vcpu)
    })
}

/// Decides whether a unit of `size` for `repo`/`branch` may start now, and
/// which CPUs it gets. `hold` is room that must stay free after it. `waiting_others` says whether jobs of other
/// repositories are queued (the per-repository CPU share applies only then).
#[allow(clippy::too_many_arguments)]
pub fn admit(
    config: &Config,
    runners: &[&Runner],
    sample: &Sample,
    size: &Size,
    repo: &str,
    branch: &str,
    waiting_others: bool,
    hold: Hold,
    now: u64,
) -> Result<Vec<u32>, Refusal> {
    let p = &config.pressure;
    let over = |value: Option<f64>, max: f64| value.is_some_and(|v| v >= max);
    // Host PSI includes memcg reclaim. Only defer to the projected floor and slice checks below
    // when a unit shows local pressure and both host measurements are available.
    if over(sample.memory_full_avg10, p.memory_full_avg10_max)
        && (sample.memory_stalls.is_empty()
            || sample.slice_gib.is_none()
            || !sample
                .mem_available_gib
                .is_some_and(|v| v > config.memory.floor_gib))
    {
        return Err(Refusal::Pressure("memory"));
    }
    if over(sample.cpu_some_avg10, p.cpu_some_avg10_max)
        && !has_idle_cpus(config, runners, sample, size)
    {
        return Err(Refusal::Pressure("cpu"));
    }
    if over(sample.io_full_avg10, p.io_full_avg10_max) {
        return Err(Refusal::Pressure("io"));
    }
    let count = |kind: Kind| runners.iter().filter(|r| r.kind == kind).count() as u32;
    let shared_count = runners
        .iter()
        .filter(|r| size_of(config, r).is_some_and(|s| s.shared && s.kind == Kind::Cli))
        .count();
    let limit_hit = match size.kind {
        Kind::Gui => count(Kind::Gui) >= config.limits.gui_max,
        Kind::Agent => count(Kind::Agent) >= config.limits.agent_max,
        Kind::Cli if size.shared => shared_count as u32 >= config.limits.shared_max,
        Kind::Cli => false,
    };
    if limit_hit {
        return Err(Refusal::KindLimit);
    }
    for cap in &config.branch_caps {
        let member =
            |repo: &str, branch: &str| in_group(&cap.repos, &cap.branch_prefix, repo, branch);
        if member(repo, branch) {
            let running = runners
                .iter()
                .filter(|r| member(&r.repo, &r.branch))
                .count() as u32;
            if running >= cap.max {
                return Err(Refusal::BranchCap);
            }
        }
    }
    if reserved_gib(config, runners) + size.reserve_gib + hold.reserve
        > config.memory.budget_gib + 1e-9
    {
        return Err(Refusal::Budget);
    }
    let Some(available) = sample.mem_available_gib else {
        return Err(Refusal::MemoryUnknown);
    };
    let expected = warming_gib(config, runners, sample, now) + size.growth_gib + hold.growth;
    if available - expected < config.memory.floor_gib {
        return Err(Refusal::Floor);
    }
    if sample
        .slice_gib
        .is_some_and(|used| used + expected > config.memory.high_gib)
    {
        return Err(Refusal::Slice);
    }
    if !shares_cpus(size) && waiting_others && config.priority(repo) != 0 {
        let held: usize = runners
            .iter()
            .filter(|r| r.repo == repo && size_of(config, r).is_some_and(|s| !shares_cpus(s)))
            .map(|r| r.cpus.len())
            .sum();
        let share = (config.cpus.len() as f64 * config.limits.repo_cpu_share).floor() as usize;
        if held + size.vcpu as usize > share {
            return Err(Refusal::RepoShare);
        }
    }
    place(config, runners, size).ok_or(Refusal::Cpu)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::config;

    fn runner(label: &str, kind: Kind, cpus: Vec<u32>, started: u64) -> Runner {
        Runner {
            unit: format!("u{started}"),
            repo: "acme/app".into(),
            label: label.into(),
            branch: "main".into(),
            kind,
            runner_id: 1,
            started,
            cpus,
            busy: true,
            job_id: 0,
            assigned_job_id: None,
            polled: 0,
        }
    }

    const NONE: Hold = Hold {
        reserve: 0.0,
        growth: 0.0,
    };

    fn calm() -> Sample {
        Sample {
            mem_available_gib: Some(50.0),
            cpu_some_avg10: Some(0.0),
            memory_full_avg10: Some(0.0),
            io_full_avg10: Some(0.0),
            ..Sample::default()
        }
    }

    #[test]
    fn parses_proc_files() {
        let psi = "some avg10=1.50 avg60=0.00 avg300=0.00 total=1\nfull avg10=0.25 avg60=0.00 avg300=0.00 total=1\n";
        assert_eq!(psi_avg10(psi, "full"), Some(0.25));
        assert_eq!(psi_avg10(psi, "some"), Some(1.5));
        assert_eq!(
            mem_available_gib("MemTotal: 1 kB\nMemAvailable:   2097152 kB\n"),
            Some(2.0)
        );
    }

    #[test]
    fn a_limit_hit_and_current_stalls_must_coincide() {
        let psi = "some avg10=1.00 avg60=0.40 total=1234567\nfull avg10=0.00 total=2\n";
        let events = "low 0\nhigh 3\nmax 9\noom 1\n";
        assert_eq!(
            MemoryStall::parse(events, psi, "6442450944\n", 1.0),
            Some(MemoryStall {
                limit_bytes: 6 << 30,
                max_events: 9,
                some_avg10: 1.0,
                some_total_us: 1234567,
            })
        );
        assert_eq!(MemoryStall::parse("max 0\n", psi, "42", 1.0), None);
        assert_eq!(MemoryStall::parse(events, psi, "42", 2.0), None);
        assert_eq!(MemoryStall::parse(events, "", "42", 1.0), None);
        assert_eq!(MemoryStall::parse(events, psi, "max", 1.0), None);
    }

    #[test]
    fn dedicated_sizes_take_distinct_cpus() {
        let c = config();
        let size = c.size("self-4vcpu-ubuntu-2404").unwrap();
        let first = admit(
            &c,
            &[],
            &calm(),
            size,
            "acme/app",
            "main",
            false,
            NONE,
            1000,
        )
        .unwrap();
        assert_eq!(first, vec![0, 1, 2, 3]);
        let r = runner("self-4vcpu-ubuntu-2404", Kind::Cli, first, 0);
        let second = admit(
            &c,
            &[&r],
            &calm(),
            size,
            "acme/app",
            "main",
            false,
            NONE,
            1000,
        )
        .unwrap();
        assert_eq!(second, vec![4, 5, 6, 7]);
    }

    #[test]
    fn refuses_under_pressure_or_without_memory() {
        let c = config();
        let size = c.size("self-2vcpu-ubuntu-2404").unwrap();
        let mut s = calm();
        s.memory_full_avg10 = Some(5.0);
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, NONE, 0),
            Err(Refusal::Pressure("memory"))
        );
        let mut s = calm();
        s.mem_available_gib = None;
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, NONE, 0),
            Err(Refusal::MemoryUnknown)
        );
        let mut s = calm();
        s.mem_available_gib = Some(12.5);
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, NONE, 0),
            Err(Refusal::Floor)
        );
    }

    fn stat(cpus: &[(u64, u64)]) -> String {
        let mut text = "cpu  1 2 3 4 5 6 7 8 9 10\n".to_string();
        for (cpu, (busy, idle)) in cpus.iter().enumerate() {
            text += &format!("cpu{cpu} {busy} 0 0 {idle} 0 0 0 0 7 0\n");
        }
        text + "intr 1 2 3\n"
    }

    #[test]
    fn idle_cpus_are_measured_between_two_readings() {
        let mut meter = IdleMeter::default();
        let mut read = |text: &str, now| meter.read(Some(text), &[0, 1], now);
        assert_eq!(read(&stat(&[(0, 0), (0, 0), (0, 0)]), 100), None);
        // Too soon to compare.
        assert_eq!(read(&stat(&[(100, 100), (0, 200), (0, 200)]), 102), None);
        // CPU 0 is half busy, CPU 1 idle; CPU 2 is not a job CPU.
        let idle = |cpus, since| Some(CpuIdle { cpus, since });
        let at_105 = stat(&[(250, 250), (0, 500), (0, 500)]);
        assert_eq!(read(&at_105, 105), idle(1.5, 100));
        // A reading soon after still compares with the one from 100.
        let at_106 = stat(&[(350, 250), (100, 500), (0, 600)]);
        assert_eq!(read(&at_106, 106), idle(250.0 / 600.0 + 500.0 / 600.0, 100));
        // Later the older reading is given up.
        let at_110 = stat(&[(750, 250), (500, 500), (0, 1000)]);
        assert_eq!(read(&at_110, 110), idle(0.0, 105));
    }

    #[test]
    fn idle_cpus_are_unknown_after_a_gap_a_clock_step_or_a_bad_reading() {
        let first = stat(&[(0, 0), (0, 0)]);
        let later = stat(&[(0, 900), (0, 900)]);
        let second = |now, text: Option<&str>, cpus: &[u32]| {
            let mut meter = IdleMeter::default();
            meter.read(Some(&first), &[0, 1], 100);
            meter.read(text, cpus, now)
        };
        assert!(second(100 + IDLE_MAX, Some(&later), &[0, 1]).is_some());
        assert_eq!(second(101 + IDLE_MAX, Some(&later), &[0, 1]), None);
        assert_eq!(second(90, Some(&later), &[0, 1]), None);
        assert_eq!(second(110, None, &[0, 1]), None);
        assert_eq!(second(110, Some("cpu0 1 2\n"), &[0, 1]), None);
        assert_eq!(second(110, Some(&later), &[0, 1, 2]), None);
        // Counters that did not move or went back.
        assert_eq!(second(110, Some(&first), &[0, 1]), None);
    }

    #[test]
    fn cpu_pressure_refuses_only_without_idle_cpus() {
        let c = config();
        let label = "self-4vcpu-ubuntu-2404";
        let size = c.size(label).unwrap();
        let mut s = calm();
        s.cpu_some_avg10 = Some(95.0);
        let refused = Err(Refusal::Pressure("cpu"));
        let ask = |s: &Sample, refs: &[&Runner]| {
            admit(&c, refs, s, size, "acme/app", "main", false, NONE, 1000).map(|_| ())
        };
        assert_eq!(ask(&s, &[]), refused);
        let mut idle = |cpus| {
            s.cpu_idle = Some(CpuIdle { cpus, since: 990 });
            s.clone()
        };
        assert_eq!(ask(&idle(3.9), &[]), refused);
        assert_eq!(ask(&idle(4.0), &[]), Ok(()));
        // The measurement does not show yet what a unit started since then will use.
        let old = runner(label, Kind::Cli, vec![0, 1, 2, 3], 989);
        let new = runner(label, Kind::Cli, vec![4, 5, 6, 7], 990);
        assert_eq!(ask(&idle(4.0), &[&old]), Ok(()));
        assert_eq!(ask(&idle(7.9), &[&old, &new]), refused);
        assert_eq!(ask(&idle(8.0), &[&old, &new]), Ok(()));
        // The other limits still apply.
        let mut s = idle(32.0);
        s.io_full_avg10 = Some(90.0);
        assert_eq!(ask(&s, &[]), Err(Refusal::Pressure("io")));
        s.io_full_avg10 = Some(0.0);
        s.mem_available_gib = Some(12.5);
        assert_eq!(ask(&s, &[]), Err(Refusal::Floor));
    }

    #[test]
    fn warming_units_count_against_the_floor_until_warm() {
        let c = config();
        let size = c.size("self-4vcpu-ubuntu-2404").unwrap();
        let r = runner("self-4vcpu-ubuntu-2404", Kind::Cli, vec![0, 1, 2, 3], 100);
        let mut s = calm();
        s.mem_available_gib = Some(12.0 + 8.0 + 8.0 - 0.5);
        assert_eq!(
            admit(&c, &[&r], &s, size, "acme/app", "main", false, NONE, 110),
            Err(Refusal::Floor)
        );
        assert!(admit(
            &c,
            &[&r],
            &s,
            size,
            "acme/app",
            "main",
            false,
            NONE,
            100 + 180
        )
        .is_ok());
    }

    #[test]
    fn budget_and_kind_limits() {
        let c = config();
        let gui = c.size("self-4vcpu-ubuntu-2404-gui").unwrap();
        let g = runner("self-4vcpu-ubuntu-2404-gui", Kind::Gui, vec![0, 1, 2, 3], 0);
        assert_eq!(
            admit(
                &c,
                &[&g],
                &calm(),
                gui,
                "acme/app",
                "main",
                false,
                NONE,
                1000
            ),
            Err(Refusal::KindLimit)
        );
        let big = c.size("self-16vcpu-ubuntu-2404").unwrap();
        let held: Vec<Runner> = (0..2)
            .map(|i| runner("self-16vcpu-ubuntu-2404", Kind::Cli, vec![], i))
            .collect();
        let refs: Vec<&Runner> = held.iter().collect();
        assert_eq!(
            admit(
                &c,
                &refs,
                &calm(),
                big,
                "acme/app",
                "main",
                false,
                NONE,
                1000
            ),
            Err(Refusal::Budget)
        );
    }

    #[test]
    fn a_non_priority_repo_keeps_to_its_share_while_others_wait() {
        let c = config();
        let size = c.size("self-8vcpu-ubuntu-2404").unwrap();
        let r = runner("self-8vcpu-ubuntu-2404", Kind::Cli, (0..8).collect(), 0);
        assert_eq!(
            admit(
                &c,
                &[&r],
                &calm(),
                size,
                "acme/app",
                "main",
                true,
                NONE,
                1000
            ),
            Err(Refusal::RepoShare)
        );
        assert!(admit(
            &c,
            &[&r],
            &calm(),
            size,
            "acme/app",
            "main",
            false,
            NONE,
            1000
        )
        .is_ok());
        assert!(admit(
            &c,
            &[&r],
            &calm(),
            size,
            "prio/app",
            "main",
            true,
            NONE,
            1000
        )
        .is_ok());
    }

    #[test]
    fn finished_jobs_cache_is_not_use() {
        // Measured on a production host: 34 GiB charged to the slice, 25 GiB of it clean cache.
        let gib = |n: u64| n << 30;
        let stat = format!("anon {}\ninactive_file {}\nfile_dirty 0\n", gib(6), gib(25));
        assert_eq!(working_set_gib(&gib(34).to_string(), &stat), Some(9.0));
        let c = config();
        let size = c.size("self-8vcpu-ubuntu-2404").unwrap();
        let mut s = calm();
        s.slice_gib = Some(9.0);
        assert!(admit(&c, &[], &s, size, "acme/app", "main", false, NONE, 1000).is_ok());
        s.slice_gib = Some(34.0);
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, NONE, 1000),
            Err(Refusal::Slice)
        );
    }

    #[test]
    fn a_warming_unit_counts_only_what_it_does_not_use_yet() {
        let c = config();
        let size = c.size("self-8vcpu-ubuntu-2404").unwrap();
        let r = runner("self-8vcpu-ubuntu-2404", Kind::Cli, (0..8).collect(), 990);
        let mut s = calm();
        s.slice_gib = Some(12.0);
        assert_eq!(
            admit(&c, &[&r], &s, size, "acme/app", "main", false, NONE, 1000),
            Err(Refusal::Slice)
        );
        s.units_gib.insert(r.unit.clone(), 10.0);
        assert!(admit(&c, &[&r], &s, size, "acme/app", "main", false, NONE, 1000).is_ok());
    }

    #[test]
    fn starting_agents_do_not_fill_the_host_on_paper() {
        // Measured on a production host: 13 GiB in use, 32 GiB expected from a few starting agents and
        // builds, and every other job waiting.
        let mut c = config();
        let label = "self-4vcpu-ubuntu-2404-agent";
        let agents: Vec<Runner> = (0..5)
            .map(|i| runner(label, Kind::Agent, vec![], 990 + i))
            .collect();
        let refs: Vec<&Runner> = agents.iter().collect();
        let mut s = calm();
        s.slice_gib = Some(13.0);
        let ask = |c: &Config| {
            let size = c.size("self-8vcpu-ubuntu-2404").unwrap();
            admit(c, &refs, &s, size, "acme/app", "main", false, NONE, 1000)
        };
        assert_eq!(ask(&c), Err(Refusal::Floor));
        for size in &mut c.sizes {
            size.growth_gib = match size.kind {
                Kind::Agent => 2.0,
                _ => size.growth_gib / 2.0,
            };
        }
        assert!(ask(&c).is_ok());
    }

    #[test]
    fn a_shared_job_is_pinned_to_the_least_loaded_pair() {
        let c = config();
        let size = c.size("self-2vcpu-ubuntu-2404").unwrap();
        let big = runner("self-8vcpu-ubuntu-2404", Kind::Cli, (0..8).collect(), 0);
        let a = admit(
            &c,
            &[&big],
            &calm(),
            size,
            "acme/app",
            "main",
            false,
            NONE,
            1000,
        )
        .unwrap();
        assert_eq!(a, vec![8, 9]);
        let light = runner("self-2vcpu-ubuntu-2404", Kind::Cli, a, 1);
        let b = admit(
            &c,
            &[&big, &light],
            &calm(),
            size,
            "acme/app",
            "main",
            false,
            NONE,
            1000,
        );
        assert_eq!(b, Ok(vec![10, 11]));
        // Shared CPUs are not taken from dedicated sizes.
        let next = c.size("self-8vcpu-ubuntu-2404").unwrap();
        let d = admit(
            &c,
            &[&big, &light],
            &calm(),
            next,
            "acme/app",
            "main",
            false,
            NONE,
            1000,
        );
        assert_eq!(d, Ok((8..16).collect()));
    }

    #[test]
    fn held_room_stays_free() {
        let c = config();
        let size = c.size("self-2vcpu-ubuntu-2404").unwrap();
        let hold = Hold::of(c.size("self-16vcpu-ubuntu-2404").unwrap());
        let mut s = calm();
        s.slice_gib = Some(8.0);
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, hold, 1000),
            Err(Refusal::Slice)
        );
        s.slice_gib = Some(2.0);
        assert!(admit(&c, &[], &s, size, "acme/app", "main", false, hold, 1000).is_ok());
    }

    #[test]
    fn an_adopted_unit_without_a_label_still_counts() {
        let c = config();
        let mut r = runner("", Kind::Cli, (0..16).collect(), 0);
        r.unit = "gh-job-cli-16c-0000abcd".into();
        let size = c.size("self-4vcpu-ubuntu-2404").unwrap();
        assert_eq!(
            admit(
                &c,
                &[&r],
                &calm(),
                size,
                "acme/app",
                "main",
                false,
                NONE,
                1000
            ),
            Err(Refusal::Cpu)
        );
    }
}
