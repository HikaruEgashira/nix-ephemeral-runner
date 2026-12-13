//! Admission: whether one more unit fits, from the configured budget and live
//! host measurements (`/proc/meminfo`, PSI). The numbers come from the config
//! that Nix renders; this module only compares them.

use crate::state::Runner;
use gh_runner_core::{BranchCap, Config, Kind, Size};
use std::collections::BTreeSet;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Sample {
    /// `MemAvailable` in GiB, `None` when it could not be read.
    pub mem_available_gib: Option<f64>,
    pub cpu_some_avg10: Option<f64>,
    pub memory_full_avg10: Option<f64>,
    pub io_full_avg10: Option<f64>,
}

/// `avg10` of the `some` or `full` line of a PSI file.
pub fn psi_avg10(text: &str, line: &str) -> Option<f64> {
    text.lines()
        .find(|l| l.starts_with(line))?
        .split_whitespace()
        .find_map(|field| field.strip_prefix("avg10="))?
        .parse()
        .ok()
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
    pub fn read() -> Sample {
        let read = |path: &str| std::fs::read_to_string(path).ok();
        Sample {
            mem_available_gib: read("/proc/meminfo").as_deref().and_then(mem_available_gib),
            cpu_some_avg10: read("/proc/pressure/cpu")
                .as_deref()
                .and_then(|t| psi_avg10(t, "some")),
            memory_full_avg10: read("/proc/pressure/memory")
                .as_deref()
                .and_then(|t| psi_avg10(t, "full")),
            io_full_avg10: read("/proc/pressure/io")
                .as_deref()
                .and_then(|t| psi_avg10(t, "full")),
        }
    }
}

#[derive(Debug, PartialEq)]
pub enum Refusal {
    Pressure(&'static str),
    MemoryUnknown,
    Floor,
    Budget,
    Cpu,
    KindLimit,
    BranchCap,
    RepoShare,
}

fn size_of<'a>(config: &'a Config, runner: &Runner) -> Option<&'a Size> {
    config.size(&runner.label)
}

/// What a running unit still adds to host memory: its full increment while it warms up, nothing after.
fn warm_increment(config: &Config, size: &Size, started: u64, now: u64) -> f64 {
    let (window, amount) = if size.shared {
        (config.memory.shared_warmup_sec, size.reserve_gib)
    } else {
        (config.memory.warmup_sec, size.mem_max_gib)
    };
    if now.saturating_sub(started) < window {
        amount
    } else {
        0.0
    }
}

fn capped(cap: &BranchCap, repo: &str, branch: &str) -> bool {
    cap.repos.iter().any(|r| r == repo)
        && !cap.branch_prefix.is_empty()
        && branch.starts_with(&cap.branch_prefix)
}

/// Decides whether a unit of `size` for `repo`/`branch` may start now, and
/// which dedicated CPUs it gets. `waiting_others` says whether jobs of other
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
    now: u64,
) -> Result<Vec<u32>, Refusal> {
    let p = &config.pressure;
    let over = |value: Option<f64>, max: f64| value.is_some_and(|v| v >= max);
    if over(sample.memory_full_avg10, p.memory_full_avg10_max) {
        return Err(Refusal::Pressure("memory"));
    }
    if over(sample.cpu_some_avg10, p.cpu_some_avg10_max) {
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
        if capped(cap, repo, branch) {
            let running = runners
                .iter()
                .filter(|r| capped(cap, &r.repo, &r.branch))
                .count() as u32;
            if running >= cap.max {
                return Err(Refusal::BranchCap);
            }
        }
    }
    let reserved: f64 = runners
        .iter()
        .filter_map(|r| size_of(config, r))
        .map(|s| s.reserve_gib)
        .sum();
    if reserved + size.reserve_gib > config.memory.budget_gib + 1e-9 {
        return Err(Refusal::Budget);
    }
    let Some(available) = sample.mem_available_gib else {
        return Err(Refusal::MemoryUnknown);
    };
    let warming: f64 = runners
        .iter()
        .filter_map(|r| size_of(config, r).map(|s| warm_increment(config, s, r.started, now)))
        .sum();
    let increment = warm_increment(config, size, now, now);
    if available - warming - increment < config.memory.floor_gib {
        return Err(Refusal::Floor);
    }
    if size.shared {
        return Ok(Vec::new());
    }
    let taken: BTreeSet<u32> = runners
        .iter()
        .flat_map(|r| r.cpus.iter().copied())
        .collect();
    if waiting_others && config.priority(repo) != 0 {
        let held: usize = runners
            .iter()
            .filter(|r| r.repo == repo)
            .map(|r| r.cpus.len())
            .sum();
        let share = (config.cpus.len() as f64 * config.limits.repo_cpu_share).floor() as usize;
        if held + size.vcpu as usize > share {
            return Err(Refusal::RepoShare);
        }
    }
    let free: Vec<u32> = config
        .cpus
        .iter()
        .copied()
        .filter(|c| !taken.contains(c))
        .collect();
    if free.len() < size.vcpu as usize {
        return Err(Refusal::Cpu);
    }
    Ok(free[..size.vcpu as usize].to_vec())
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
        }
    }

    fn calm() -> Sample {
        Sample {
            mem_available_gib: Some(50.0),
            cpu_some_avg10: Some(0.0),
            memory_full_avg10: Some(0.0),
            io_full_avg10: Some(0.0),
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
    fn dedicated_sizes_take_distinct_cpus() {
        let c = config();
        let size = c.size("self-4vcpu-ubuntu-2404").unwrap();
        let first = admit(&c, &[], &calm(), size, "acme/app", "main", false, 1000).unwrap();
        assert_eq!(first, vec![0, 1, 2, 3]);
        let r = runner("self-4vcpu-ubuntu-2404", Kind::Cli, first, 0);
        let second = admit(&c, &[&r], &calm(), size, "acme/app", "main", false, 1000).unwrap();
        assert_eq!(second, vec![4, 5, 6, 7]);
    }

    #[test]
    fn refuses_under_pressure_or_without_memory() {
        let c = config();
        let size = c.size("self-2vcpu-ubuntu-2404").unwrap();
        let mut s = calm();
        s.memory_full_avg10 = Some(5.0);
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, 0),
            Err(Refusal::Pressure("memory"))
        );
        let mut s = calm();
        s.mem_available_gib = None;
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, 0),
            Err(Refusal::MemoryUnknown)
        );
        let mut s = calm();
        s.mem_available_gib = Some(12.5);
        assert_eq!(
            admit(&c, &[], &s, size, "acme/app", "main", false, 0),
            Err(Refusal::Floor)
        );
    }

    #[test]
    fn warming_units_count_against_the_floor_until_warm() {
        let c = config();
        let size = c.size("self-4vcpu-ubuntu-2404").unwrap();
        let r = runner("self-4vcpu-ubuntu-2404", Kind::Cli, vec![0, 1, 2, 3], 100);
        let mut s = calm();
        s.mem_available_gib = Some(12.0 + 8.0 + 8.0 - 0.5);
        assert_eq!(
            admit(&c, &[&r], &s, size, "acme/app", "main", false, 110),
            Err(Refusal::Floor)
        );
        assert!(admit(&c, &[&r], &s, size, "acme/app", "main", false, 100 + 180).is_ok());
    }

    #[test]
    fn budget_and_kind_limits() {
        let c = config();
        let gui = c.size("self-4vcpu-ubuntu-2404-gui").unwrap();
        let g = runner("self-4vcpu-ubuntu-2404-gui", Kind::Gui, vec![0, 1, 2, 3], 0);
        assert_eq!(
            admit(&c, &[&g], &calm(), gui, "acme/app", "main", false, 1000),
            Err(Refusal::KindLimit)
        );
        let big = c.size("self-16vcpu-ubuntu-2404").unwrap();
        let held: Vec<Runner> = (0..2)
            .map(|i| runner("self-16vcpu-ubuntu-2404", Kind::Cli, vec![], i))
            .collect();
        let refs: Vec<&Runner> = held.iter().collect();
        assert_eq!(
            admit(&c, &refs, &calm(), big, "acme/app", "main", false, 1000),
            Err(Refusal::Budget)
        );
    }

    #[test]
    fn a_non_priority_repo_keeps_to_its_share_while_others_wait() {
        let c = config();
        let size = c.size("self-8vcpu-ubuntu-2404").unwrap();
        let r = runner("self-8vcpu-ubuntu-2404", Kind::Cli, (0..8).collect(), 0);
        assert_eq!(
            admit(&c, &[&r], &calm(), size, "acme/app", "main", true, 1000),
            Err(Refusal::RepoShare)
        );
        assert!(admit(&c, &[&r], &calm(), size, "acme/app", "main", false, 1000).is_ok());
        assert!(admit(&c, &[&r], &calm(), size, "prio/app", "main", true, 1000).is_ok());
    }
}
