//! The dispatcher: SQS → admission → JIT → slot.

pub mod aws;
pub mod metrics;
pub mod pool;
pub mod select;
pub mod state;

use gh_runner_core::{Config, Size};

/// The `systemd-run` command that starts one slot. Limits come from the size row.
pub fn unit_command(
    config: &Config,
    size: &Size,
    unit: &str,
    cpus: &[u32],
    repo: &str,
    path: &str,
) -> Vec<String> {
    let all: Vec<String> = config.cpus.iter().map(u32::to_string).collect();
    let mine: Vec<String> = cpus.iter().map(u32::to_string).collect();
    let owner = repo.split('/').next().unwrap_or_default();
    let allowed = if cpus.is_empty() {
        all.join(",")
    } else {
        mine.join(",")
    };
    let mut cmd: Vec<String> = vec![
        "systemd-run".into(),
        "--quiet".into(),
        "--collect".into(),
        format!("--unit={unit}"),
        format!("--slice={}", config.slice),
        "--property=KillMode=mixed".into(),
        format!(
            "--property=ExecStopPost={} cleanup {unit}",
            config.paths.slot
        ),
        "--setenv=GH_RUNNER_POST_STOP=1".into(),
        // The job's own dockerd creates cgroups below the unit.
        "--property=Delegate=yes".into(),
        format!("--property=AllowedCPUs={allowed}"),
        format!(
            "--property=MemoryMax={}M",
            (size.mem_max_gib * 1024.0).round() as u64
        ),
        "--property=MemorySwapMax=0".into(),
        // Every job gets the same share of the slice's disk time. 100 is systemd's default; naming it
        // enables the io controller for the unit without relying on `Delegate`.
        "--property=IOWeight=100".into(),
    ];
    if let Some(quota) = size.cpu_quota_percent {
        cmd.push(format!("--property=CPUQuota={quota}%"));
    }
    if let Some(weight) = size.cpu_weight {
        cmd.push(format!("--property=CPUWeight={weight}"));
    }
    cmd.extend([
        // A transient unit gets the manager's minimal PATH; on NixOS that lacks even bash.
        format!("--setenv=PATH={path}"),
        format!("--setenv=GH_RUNNER_VCPU={}", size.vcpu),
        format!("--setenv=GH_RUNNER_MEM_GIB={}", size.mem_max_gib),
        // The shared cache is partitioned per owner; a JIT runner only takes jobs of its repository.
        format!("--setenv=GH_JOB_OWNER={owner}"),
    ]);
    let shown = config.metrics.as_ref();
    if shown.is_some_and(|m| m.label == size.label && m.repos.iter().any(|r| r == repo)) {
        cmd.push("--setenv=GH_RUNNER_METRICS=1".into());
    }
    cmd.extend([
        config.paths.slot.clone(),
        size.kind.slot_kind().into(),
        unit.into(),
    ]);
    cmd
}

/// Runners whose unit is still loaded, given the output of
/// `systemctl list-units --all --plain --no-legend <prefix>-*`.
pub fn live_units(list: &str) -> Vec<String> {
    list.lines()
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            let unit = fields.next()?.strip_suffix(".service")?;
            let _load = fields.next()?;
            let active = fields.next()?;
            matches!(
                active,
                "active" | "activating" | "deactivating" | "reloading"
            )
            .then(|| unit.to_string())
        })
        .collect()
}

/// CPU numbers of systemd's `AllowedCPUs` ("0-3 8" or "0-3,8").
pub fn parse_cpus(text: &str) -> Vec<u32> {
    text.split([',', ' '])
        .filter_map(|part| match part.split_once('-') {
            Some((a, b)) => Some(a.parse().ok()?..=b.parse().ok()?),
            None => part.parse().ok().map(|n| n..=n),
        })
        .flatten()
        .collect()
}

#[cfg(test)]
pub(crate) mod tests {
    use gh_runner_core::Config;

    /// The config `nix/lib.nix` renders for the example in `nix/tests/config.nix`.
    pub fn config() -> Config {
        Config::from_json(include_str!("../../../nix/tests/config.json")).unwrap()
    }

    #[test]
    fn unit_command_carries_the_size_limits() {
        let c = config();
        let size = c.size("self-4vcpu-ubuntu-2404").unwrap();
        let cmd = super::unit_command(
            &c,
            size,
            "gh-job-cli-4c-0000abcd",
            &[4, 5, 6, 7],
            "acme/app",
            "/bin",
        );
        assert!(cmd.contains(&"--property=AllowedCPUs=4,5,6,7".to_string()));
        assert!(cmd.contains(&"--property=MemoryMax=8192M".to_string()));
        assert!(cmd.contains(&"--property=IOWeight=100".to_string()));
        assert!(cmd.contains(&"--setenv=GH_JOB_OWNER=acme".to_string()));
        assert_eq!(
            cmd[cmd.len() - 2..],
            ["cli".to_string(), "gh-job-cli-4c-0000abcd".to_string()]
        );
        let agent = c.size("self-2vcpu-ubuntu-2404-agent").unwrap();
        let cmd = super::unit_command(
            &c,
            agent,
            "gh-job-agent-2c-0000abcd",
            &[],
            "acme/app",
            "/bin",
        );
        assert!(cmd.contains(&"--property=CPUQuota=200%".to_string()));
        assert!(cmd.contains(&"--property=IOWeight=100".to_string()));
        assert_eq!(cmd[cmd.len() - 2], "cli");
    }

    #[test]
    fn metrics_are_shown_to_the_configured_repos_only() {
        let c = config();
        let size = c.size("self-2vcpu-ubuntu-2404").unwrap();
        let shown = |repo| {
            let cmd =
                super::unit_command(&c, size, "gh-job-cli-2c-0000abcd", &[0, 1], repo, "/bin");
            assert!(cmd.contains(&"--property=AllowedCPUs=0,1".to_string()));
            cmd.contains(&"--setenv=GH_RUNNER_METRICS=1".to_string())
        };
        assert!(shown("acme/app"));
        assert!(!shown("acme/other"));
    }

    #[test]
    fn parses_cpu_lists() {
        assert_eq!(super::parse_cpus("0-2 8,10-11"), vec![0, 1, 2, 8, 10, 11]);
        assert!(super::parse_cpus("").is_empty());
    }

    #[test]
    fn lists_live_units() {
        let list = "gh-job-cli-2c-00000001.service loaded active running x\n\
                    gh-job-cli-2c-00000002.service loaded failed failed x\n\
                    gh-job-cli-2c-00000003.service loaded activating start x\n";
        assert_eq!(
            super::live_units(list),
            vec!["gh-job-cli-2c-00000001", "gh-job-cli-2c-00000003"]
        );
    }
}
