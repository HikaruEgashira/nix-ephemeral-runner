//! gh-runner-cache-mount <job pid> <allowed root> <host path> <job path> [<host path> <job path> ...]
//!
//! Binds host directories into a running job's mount namespace, idmapped through
//! the job's user namespace (job uid 1001 = host uid 1001), like nspawn's
//! `--bind=...:idmap`. Each host path is opened without following a final
//! symlink (`O_NOFOLLOW`), must be a directory, and must resolve under the
//! allowed root; the verified descriptor itself is cloned (`open_tree`), so the
//! path is never looked up again. The detached mounts are attached with
//! `move_mount` after `setns` into the job's mount namespace.

#[cfg(target_os = "linux")]
mod linux {
    use std::ffi::CString;
    use std::io::Error;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
    use std::path::Path;

    const OPEN_TREE_CLONE: libc::c_uint = 1;
    const OPEN_TREE_CLOEXEC: libc::c_uint = libc::O_CLOEXEC as libc::c_uint;
    const AT_EMPTY_PATH: libc::c_uint = 0x1000;
    const AT_SYMLINK_NOFOLLOW: libc::c_uint = 0x100;
    const MOVE_MOUNT_F_EMPTY_PATH: libc::c_uint = 0x4;
    const MOUNT_ATTR_IDMAP: u64 = 0x0010_0000;

    #[repr(C)]
    struct MountAttr {
        attr_set: u64,
        attr_clr: u64,
        propagation: u64,
        userns_fd: u64,
    }

    fn check(r: libc::c_long, what: &str) -> Result<libc::c_long, String> {
        if r < 0 {
            Err(format!("{what}: {}", Error::last_os_error()))
        } else {
            Ok(r)
        }
    }

    fn open(path: &str, flags: libc::c_int) -> Result<OwnedFd, String> {
        let c = CString::new(path).map_err(|_| format!("{path}: NUL in path"))?;
        // SAFETY: c is a valid NUL-terminated string.
        let fd = unsafe { libc::open(c.as_ptr(), flags | libc::O_CLOEXEC) };
        if fd < 0 {
            return Err(format!("{path}: {}", Error::last_os_error()));
        }
        // SAFETY: fd was just returned by open and is owned here.
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }

    /// Opens `src` without following a final symlink and checks it is a directory under `under`.
    /// An intermediate symlink is caught by the real path of the descriptor.
    pub fn open_checked(src: &str, under: &str) -> Result<OwnedFd, String> {
        let fd = open(src, libc::O_PATH | libc::O_NOFOLLOW | libc::O_DIRECTORY)?;
        let real = std::fs::read_link(format!("/proc/self/fd/{}", fd.as_raw_fd()))
            .map_err(|e| format!("{src}: {e}"))?;
        let root = std::fs::canonicalize(under).map_err(|e| format!("{under}: {e}"))?;
        if real == root || !real.starts_with(&root) {
            return Err(format!(
                "{src} resolves to {}, outside {}",
                real.display(),
                root.display()
            ));
        }
        if !Path::new(&format!("/proc/self/fd/{}", fd.as_raw_fd())).is_dir() {
            return Err(format!("{src} is not a directory"));
        }
        Ok(fd)
    }

    pub fn run(args: &[String]) -> Result<(), String> {
        if args.len() < 4 || !(args.len() - 2).is_multiple_of(2) {
            return Err(
                "usage: gh-runner-cache-mount <pid> <allowed root> <host path> <job path> ..."
                    .into(),
            );
        }
        let pid: u32 = args[0].parse().map_err(|_| "invalid pid".to_string())?;
        let under = &args[1];
        let userns = open(&format!("/proc/{pid}/ns/user"), libc::O_RDONLY)?;
        let empty = CString::new("").expect("empty string has no NUL");
        let mut trees: Vec<(OwnedFd, String)> = Vec::new();
        for pair in args[2..].chunks(2) {
            let (src, dst) = (&pair[0], &pair[1]);
            let path = open_checked(src, under)?;
            let flags = OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC | AT_SYMLINK_NOFOLLOW | AT_EMPTY_PATH;
            // SAFETY: open_tree takes a dirfd, a C string and flags.
            let tree = check(
                unsafe {
                    libc::syscall(libc::SYS_open_tree, path.as_raw_fd(), empty.as_ptr(), flags)
                },
                &format!("open_tree {src}"),
            )? as RawFd;
            // SAFETY: tree is a new descriptor owned here.
            let tree = unsafe { OwnedFd::from_raw_fd(tree) };
            let attr = MountAttr {
                attr_set: MOUNT_ATTR_IDMAP,
                attr_clr: 0,
                propagation: 0,
                userns_fd: userns.as_raw_fd() as u64,
            };
            // SAFETY: attr outlives the call and its size is passed.
            check(
                unsafe {
                    libc::syscall(
                        libc::SYS_mount_setattr,
                        tree.as_raw_fd(),
                        empty.as_ptr(),
                        AT_EMPTY_PATH,
                        &attr as *const MountAttr,
                        std::mem::size_of::<MountAttr>(),
                    )
                },
                &format!("idmap {src}"),
            )?;
            trees.push((tree, dst.clone()));
        }
        let mntns = open(&format!("/proc/{pid}/ns/mnt"), libc::O_RDONLY)?;
        // SAFETY: mntns is a namespace descriptor.
        check(
            unsafe { libc::setns(mntns.as_raw_fd(), libc::CLONE_NEWNS) } as libc::c_long,
            "setns",
        )?;
        for (tree, dst) in &trees {
            let target = CString::new(dst.as_str()).map_err(|_| format!("{dst}: NUL in path"))?;
            // SAFETY: both strings are valid; tree is a detached mount.
            check(
                unsafe {
                    libc::syscall(
                        libc::SYS_move_mount,
                        tree.as_raw_fd(),
                        empty.as_ptr(),
                        libc::AT_FDCWD,
                        target.as_ptr(),
                        MOVE_MOUNT_F_EMPTY_PATH,
                    )
                },
                &format!("move_mount {dst}"),
            )?;
        }
        Ok(())
    }

    #[cfg(test)]
    mod tests {
        #[test]
        fn refuses_symlinks_and_paths_outside_the_root() {
            let base =
                std::env::temp_dir().join(format!("cache-mount-test-{}", std::process::id()));
            let root = base.join("sealed");
            std::fs::create_dir_all(root.join("part/data")).unwrap();
            std::os::unix::fs::symlink("/", root.join("escape")).unwrap();
            let r = root.to_str().unwrap();
            assert!(super::open_checked(&format!("{r}/part/data"), r).is_ok());
            assert!(super::open_checked(&format!("{r}/escape"), r).is_err());
            assert!(super::open_checked("/tmp", r).is_err());
            assert!(super::open_checked(r, r).is_err());
            std::fs::remove_dir_all(base).unwrap();
        }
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
            eprintln!("gh-runner-cache-mount: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}
