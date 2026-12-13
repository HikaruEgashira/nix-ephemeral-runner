//! gh-runner-worktree <create|destroy> <id> [<parent>]
//!
//! Manages a job's disposable work folder `<parent>/<id>` (default `/w`). On
//! Btrfs it is an empty subvolume created and destroyed by ioctl, so a job's
//! checkout never seeds another job; elsewhere (`ENOTTY`) a plain 0700
//! directory. Prints `btrfs`, `directory` or `absent`.

/// `[0-9a-f]{8}` or `sync[0-9a-f]{4}`: the unit-name suffix.
pub fn valid_id(id: &str) -> bool {
    let hex = |s: &str| {
        s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    };
    id.len() == 8 && (hex(id) || (id.starts_with("sync") && hex(&id[4..])))
}

#[cfg(target_os = "linux")]
mod linux {
    use std::ffi::CString;
    use std::io::Error;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    const BTRFS_IOC_SUBVOL_CREATE: libc::c_ulong = 0x5000_940E;
    const BTRFS_IOC_SNAP_DESTROY: libc::c_ulong = 0x5000_940F;
    const BTRFS_FIRST_FREE_OBJECTID: u64 = 256;

    #[repr(C)]
    struct VolArgs {
        fd: i64,
        name: [u8; 4088],
    }

    fn args(name: &str) -> VolArgs {
        let mut a = VolArgs {
            fd: 0,
            name: [0; 4088],
        };
        a.name[..name.len()].copy_from_slice(name.as_bytes());
        a
    }

    fn ioctl(dir: &OwnedFd, request: libc::c_ulong, name: &str) -> std::io::Result<()> {
        let mut a = args(name);
        // SAFETY: a is a btrfs_ioctl_vol_args of the right size.
        if unsafe { libc::ioctl(dir.as_raw_fd(), request as _, &mut a as *mut VolArgs) } < 0 {
            Err(Error::last_os_error())
        } else {
            Ok(())
        }
    }

    fn open_dir(path: &str) -> std::io::Result<OwnedFd> {
        let c = CString::new(path).map_err(Error::other)?;
        // SAFETY: c is NUL-terminated.
        let fd = unsafe {
            libc::open(
                c.as_ptr(),
                libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        };
        if fd < 0 {
            return Err(Error::last_os_error());
        }
        // SAFETY: fd is new and owned here.
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    }

    /// Deletes nested subvolumes that a job created inside its work folder, deepest first.
    fn destroy_nested(path: &std::path::Path) -> std::io::Result<()> {
        use std::os::unix::fs::MetadataExt;
        for entry in std::fs::read_dir(path)? {
            let entry = entry?;
            let meta = std::fs::symlink_metadata(entry.path())?;
            if meta.is_dir() {
                destroy_nested(&entry.path())?;
                if meta.ino() == BTRFS_FIRST_FREE_OBJECTID {
                    let parent = open_dir(
                        path.to_str()
                            .ok_or_else(|| Error::other("non-UTF-8 path"))?,
                    )?;
                    ioctl(
                        &parent,
                        BTRFS_IOC_SNAP_DESTROY,
                        entry.file_name().to_str().unwrap_or_default(),
                    )?;
                }
            }
        }
        Ok(())
    }

    pub fn run(action: &str, id: &str, parent: &str) -> Result<&'static str, String> {
        let dir = open_dir(parent).map_err(|e| format!("{parent}: {e}"))?;
        let target = std::path::Path::new(parent).join(id);
        let request = if action == "create" {
            BTRFS_IOC_SUBVOL_CREATE
        } else {
            BTRFS_IOC_SNAP_DESTROY
        };
        match ioctl(&dir, request, id) {
            Ok(()) => return Ok("btrfs"),
            Err(e) if action == "destroy" && e.raw_os_error() == Some(libc::ENOTEMPTY) => {
                destroy_nested(&target).map_err(|e| e.to_string())?;
                ioctl(&dir, request, id).map_err(|e| e.to_string())?;
                return Ok("btrfs");
            }
            Err(e) if action == "destroy" && e.raw_os_error() == Some(libc::ENOENT) => {
                return Ok("absent")
            }
            Err(e) if e.raw_os_error() == Some(libc::ENOTTY) => {}
            // Not a subvolume (a plain directory on Btrfs): fall through to rmdir.
            Err(e) if action == "destroy" && e.raw_os_error() == Some(libc::EINVAL) => {}
            Err(e) => return Err(format!("{}: {e}", target.display())),
        }
        if action == "create" {
            use std::os::unix::fs::DirBuilderExt;
            std::fs::DirBuilder::new()
                .mode(0o700)
                .create(&target)
                .map_err(|e| e.to_string())?;
        } else if std::fs::symlink_metadata(&target).is_ok() {
            std::fs::remove_dir_all(&target).map_err(|e| e.to_string())?;
        } else {
            return Ok("absent");
        }
        Ok("directory")
    }
}

fn main() -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (action, id) = match args.as_slice() {
        [a, i] | [a, i, _] if (a == "create" || a == "destroy") && valid_id(i) => {
            (a.as_str(), i.as_str())
        }
        _ => {
            eprintln!("usage: gh-runner-worktree <create|destroy> <id> [<parent>]");
            return std::process::ExitCode::FAILURE;
        }
    };
    let parent = args.get(2).map_or("/w", String::as_str);
    #[cfg(target_os = "linux")]
    let result = linux::run(action, id, parent);
    #[cfg(not(target_os = "linux"))]
    let result: Result<&str, String> = {
        let _ = (action, id, parent);
        Err("Linux only".into())
    };
    match result {
        Ok(mode) => {
            println!("{mode}");
            std::process::ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("gh-runner-worktree: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn ids() {
        assert!(super::valid_id("0123abcd"));
        assert!(super::valid_id("sync00ff"));
        assert!(!super::valid_id("../etc0"));
        assert!(!super::valid_id("0123ABCD"));
        assert!(!super::valid_id("0123abc"));
    }
}
