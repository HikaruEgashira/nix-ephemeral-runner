//! gh-runner-fast-entry <command...>
//!
//! Entry point of a shared 2-vCPU job inside its container (run as the job's
//! root, which is an unprivileged uid on the host):
//!
//! 1. configures the veth that `gh-runner-slot` moved into the job's network
//!    namespace (`GH_JOB_IF`, `GH_JOB_ADDR`, `GH_JOB_GW`);
//! 2. listens on `/run/docker.sock` (root:docker 0660) and forks a child that,
//!    on the first connection, execs `dockerd --host=fd://` with the listener as
//!    FD 3 (socket activation), so jobs that never use Docker never pay for it;
//! 3. reads and deletes `/etc/gh-job.env` (the JIT config), then drops to the
//!    `runner` user and execs the command. Secrets are read only after the
//!    listener child has been forked, so dockerd never inherits them.

#[cfg(target_os = "linux")]
mod linux {
    use std::ffi::CString;
    use std::io::Error;
    use std::os::fd::IntoRawFd;
    use std::os::unix::net::UnixListener;
    use std::process::Command;
    use std::time::{Duration, Instant};

    fn ip(args: &[&str]) -> Result<(), String> {
        let status = Command::new("ip")
            .args(args)
            .status()
            .map_err(|e| format!("ip: {e}"))?;
        status
            .success()
            .then_some(())
            .ok_or_else(|| format!("ip {}: {status}", args.join(" ")))
    }

    fn network() -> Result<(), String> {
        let (Ok(interface), Ok(address), Ok(gateway)) = (
            std::env::var("GH_JOB_IF"),
            std::env::var("GH_JOB_ADDR"),
            std::env::var("GH_JOB_GW"),
        ) else {
            return Ok(());
        };
        let name = CString::new(interface.as_str()).map_err(|e| e.to_string())?;
        let deadline = Instant::now() + Duration::from_secs(10);
        // SAFETY: name is NUL-terminated.
        while unsafe { libc::if_nametoindex(name.as_ptr()) } == 0 {
            if Instant::now() >= deadline {
                return Err(format!("{interface} did not appear"));
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        ip(&["link", "set", "lo", "up"])?;
        ip(&["link", "set", &interface, "name", "eth0"])?;
        ip(&["addr", "add", &address, "dev", "eth0"])?;
        ip(&["link", "set", "eth0", "up"])?;
        ip(&["route", "add", "default", "via", &gateway])?;
        for k in ["GH_JOB_IF", "GH_JOB_ADDR", "GH_JOB_GW"] {
            std::env::remove_var(k);
        }
        Ok(())
    }

    fn docker_gid() -> Option<u32> {
        let groups = std::fs::read_to_string("/etc/group").ok()?;
        groups.lines().find_map(|l| {
            let mut f = l.split(':');
            (f.next()? == "docker").then(|| f.nth(1)?.parse().ok())?
        })
    }

    fn docker_socket(dockerd: &str) -> Result<(), String> {
        let path = "/run/docker.sock";
        let listener = UnixListener::bind(path).map_err(|e| format!("{path}: {e}"))?;
        let c = CString::new(path).expect("static path");
        // SAFETY: c is NUL-terminated.
        unsafe {
            libc::chown(c.as_ptr(), 0, docker_gid().unwrap_or(0));
            libc::chmod(c.as_ptr(), 0o660);
        }
        // SAFETY: the child only calls async-signal-safe functions before exec.
        match unsafe { libc::fork() } {
            -1 => Err(format!("fork: {}", Error::last_os_error())),
            0 => {
                let fd = listener.into_raw_fd();
                let log = CString::new("/var/log/dockerd.log").expect("static path");
                let daemon = CString::new(dockerd).unwrap_or_default();
                let arg = CString::new("--host=fd://").expect("static");
                let pid =
                    CString::new(format!("LISTEN_PID={}", std::process::id())).unwrap_or_default();
                let fds = CString::new("LISTEN_FDS=1").expect("static");
                let path_env = CString::new(format!(
                    "PATH={}",
                    std::env::var("PATH").unwrap_or_default()
                ))
                .unwrap_or_default();
                // SAFETY: plain syscalls on owned descriptors, then exec.
                unsafe {
                    let mut set: libc::fd_set = std::mem::zeroed();
                    libc::FD_ZERO(&mut set);
                    libc::FD_SET(fd, &mut set);
                    libc::select(
                        fd + 1,
                        &mut set,
                        std::ptr::null_mut(),
                        std::ptr::null_mut(),
                        std::ptr::null_mut(),
                    );
                    let out = libc::open(
                        log.as_ptr(),
                        libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC,
                        0o600,
                    );
                    if out >= 0 {
                        libc::dup2(out, 1);
                        libc::dup2(out, 2);
                    }
                    if fd != 3 {
                        libc::dup2(fd, 3);
                    }
                    let flags = libc::fcntl(3, libc::F_GETFD);
                    libc::fcntl(3, libc::F_SETFD, flags & !libc::FD_CLOEXEC);
                    // LISTEN_PID must be the exec'd process: the child keeps its pid across exec.
                    let pid = CString::new(format!("LISTEN_PID={}", libc::getpid())).unwrap_or(pid);
                    let argv = [daemon.as_ptr(), arg.as_ptr(), std::ptr::null()];
                    let envp = [
                        pid.as_ptr(),
                        fds.as_ptr(),
                        path_env.as_ptr(),
                        std::ptr::null(),
                    ];
                    libc::execve(daemon.as_ptr(), argv.as_ptr(), envp.as_ptr());
                    libc::_exit(127);
                }
            }
            _ => {
                drop(listener);
                Ok(())
            }
        }
    }

    fn secrets(path: &str) {
        let Ok(text) = std::fs::read_to_string(path) else {
            return;
        };
        for line in text.split('\n') {
            // The value is everything after the first '=' (base64 padding included).
            if let Some((k, v)) = line.split_once('=') {
                if !k.is_empty() {
                    std::env::set_var(k, v);
                }
            }
        }
        let _ = std::fs::remove_file(path);
    }

    pub fn run(command: &[String]) -> Result<(), String> {
        if command.is_empty() {
            return Err("usage: gh-runner-fast-entry <command...>".into());
        }
        network()?;
        docker_socket("/usr/bin/dockerd")?;
        secrets("/etc/gh-job.env");
        for (k, v) in [
            ("HOME", "/home/runner"),
            ("USER", "runner"),
            ("LOGNAME", "runner"),
        ] {
            std::env::set_var(k, v);
        }
        std::env::set_var(
            "ACTIONS_RUNNER_HOOK_JOB_STARTED",
            "/usr/local/bin/cache-select.sh",
        );
        let mut setpriv = Command::new("/usr/bin/setpriv");
        setpriv
            .args(["--reuid=runner", "--regid=runner", "--init-groups"])
            .args(command);
        use std::os::unix::process::CommandExt;
        let error = setpriv.exec();
        Err(format!("setpriv: {error}"))
    }
}

fn main() -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    #[cfg(target_os = "linux")]
    let result = linux::run(&args);
    #[cfg(not(target_os = "linux"))]
    let result: Result<(), String> = {
        let _ = args;
        Err("Linux only".into())
    };
    match result {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("gh-runner-fast-entry: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}
