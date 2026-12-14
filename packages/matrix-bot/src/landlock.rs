use std::{io, path::Path};

use anyhow::{Context, Result};
use landlock::{
    ABI, Access, AccessFs, AccessNet, BitFlags, CompatLevel, Compatible, NetPort, PathBeneath,
    PathFd, PathFdError, Ruleset, RulesetAttr, RulesetCreated, RulesetCreatedAttr, Scope,
};

const TARGET_ABI: ABI = ABI::V10;

fn add_optional_path_rule(
    ruleset: RulesetCreated,
    path: &Path,
    access: BitFlags<AccessFs>,
) -> Result<RulesetCreated> {
    let fd = match PathFd::new(path) {
        Ok(fd) => fd,
        Err(PathFdError::OpenCall { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
            return Ok(ruleset);
        }
        Err(err) => {
            return Err(err)
                .with_context(|| format!("open path for Landlock rule: {}", path.display()));
        }
    };
    ruleset
        .add_rule(PathBeneath::new(fd, access))
        .with_context(|| format!("add Landlock rule for {}", path.display()))
}

fn create_ruleset() -> Result<RulesetCreated> {
    Ruleset::default()
        .set_compatibility(CompatLevel::HardRequirement)
        .handle_access(AccessFs::from_all(TARGET_ABI))
        .context("handle Landlock FS access rights")?
        .handle_access(AccessNet::from_all(TARGET_ABI))
        .context("handle Landlock network access rights")?
        .scope(Scope::from_all(TARGET_ABI))
        .context("handle Landlock scopes")?
        .create()
        .context("create Landlock ruleset")
}

/// Must be called before starting any multi-threaded runtime (e.g. Tokio)
/// because the `landlock` crate restricts only the calling thread; spawned
/// worker threads inherit the domain.
pub(crate) fn confine(
    state_dir: &Path,
    connect_tcp_ports: &[u16],
    bind_tcp_port: Option<u16>,
) -> Result<()> {
    let rw_noexec = AccessFs::ReadFile
        | AccessFs::ReadDir
        | AccessFs::WriteFile
        | AccessFs::RemoveDir
        | AccessFs::RemoveFile
        | AccessFs::MakeDir
        | AccessFs::MakeReg
        | AccessFs::Refer
        | AccessFs::Truncate;
    let ro_noexec = AccessFs::ReadFile | AccessFs::ReadDir;

    let mut ruleset = create_ruleset()?;

    let state_fd = PathFd::new(state_dir)
        .with_context(|| format!("open state directory for Landlock: {}", state_dir.display()))?;
    ruleset = ruleset
        .add_rule(PathBeneath::new(state_fd, rw_noexec))
        .context("add Landlock rule for state directory")?;

    // SQLite writes spill/journal files to TMPDIR (isolated by PrivateTmp=true).
    ruleset = add_optional_path_rule(ruleset, &std::env::temp_dir(), rw_noexec)?;

    // tzdata/locales live under /nix/store (TLS roots are loaded before confine).
    ruleset = add_optional_path_rule(ruleset, Path::new("/nix/store"), ro_noexec)?;

    // SQLite's unixRandomness opens /dev/urandom, glibc's __get_nprocs() reads
    // /sys/devices/system/cpu/online, and deadpool's available_parallelism()
    // reads /proc/self/{cgroup,mountinfo} and cgroup CPU quota files.
    for ro_file in [
        "/dev/urandom",
        "/sys/devices/system/cpu/online",
        "/proc/self/cgroup",
        "/proc/self/mountinfo",
    ] {
        ruleset = add_optional_path_rule(ruleset, Path::new(ro_file), AccessFs::ReadFile.into())?;
    }
    // File reads only (no ReadDir); ProtectControlGroups="private" isolates this subtree.
    ruleset = add_optional_path_rule(
        ruleset,
        Path::new("/sys/fs/cgroup"),
        AccessFs::ReadFile.into(),
    )?;

    for &port in connect_tcp_ports {
        ruleset = ruleset
            .add_rule(NetPort::new(port, AccessNet::ConnectTcp))
            .with_context(|| format!("add Landlock TCP connect rule for port {port}"))?;
    }

    if let Some(port) = bind_tcp_port {
        ruleset = ruleset
            .add_rule(NetPort::new(port, AccessNet::BindTcp))
            .with_context(|| format!("add Landlock TCP bind rule for port {port}"))?;
    }

    ruleset
        .restrict_self()
        .context("apply Landlock ruleset to self")?;

    Ok(())
}

#[cfg(test)]
mod tests {
    use std::{
        ffi::OsStr,
        net::{TcpListener, TcpStream},
        path::PathBuf,
        process::Command,
    };

    use super::*;
    use crate::tests::TestDir;

    const HELPER_ENV: &str = "MATRIX_BOT_LANDLOCK_HELPER";

    fn kernel_supports_target_abi() -> bool {
        create_ruleset().is_ok()
    }

    fn run_in_subprocess(test_name: &str, envs: &[(&str, &OsStr)]) {
        if !kernel_supports_target_abi() {
            eprintln!("skipping landlock test: kernel does not support {TARGET_ABI:?}");
            return;
        }

        let mut cmd = Command::new(std::env::current_exe().unwrap());
        cmd.arg("--exact").arg(test_name).env(HELPER_ENV, "1");
        for (k, v) in envs {
            cmd.env(k, v);
        }
        let output = cmd.output().expect("spawn landlock helper");
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "landlock helper failed ({}):\nstdout:\n{stdout}\nstderr:\n{stderr}",
            output.status,
        );
        assert!(
            stdout.contains(&format!("test {test_name} ... ok")),
            "landlock helper did not run {test_name}:\nstdout:\n{stdout}\nstderr:\n{stderr}",
        );
    }

    #[test]
    fn landlock_enforces_fs_boundaries() {
        if std::env::var(HELPER_ENV).as_deref() == Ok("1") {
            let state_dir = PathBuf::from(std::env::var_os("TEST_STATE_DIR").unwrap());
            let denied_file = PathBuf::from(std::env::var_os("TEST_DENIED_FILE").unwrap());

            confine(&state_dir, &[], None).expect("confine should succeed");

            let state_file = state_dir.join("ok.txt");
            std::fs::write(&state_file, b"ok").expect("write inside state_dir should succeed");
            assert_eq!(std::fs::read(&state_file).unwrap(), b"ok");

            let tmp_file = std::env::temp_dir().join("tmp.txt");
            std::fs::write(&tmp_file, b"tmp").expect("write inside TMPDIR should succeed");
            assert_eq!(std::fs::read(&tmp_file).unwrap(), b"tmp");

            let err = std::fs::read(&denied_file).expect_err("read outside allowed dirs must fail");
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);

            let mut urandom = std::fs::File::open("/dev/urandom")
                .expect("read-only open of /dev/urandom should succeed");
            let mut buf = [0u8; 8];
            std::io::Read::read_exact(&mut urandom, &mut buf)
                .expect("read from /dev/urandom should succeed");

            if Path::new("/sys/devices/system/cpu/online").exists() {
                let online = std::fs::read_to_string("/sys/devices/system/cpu/online")
                    .expect("read of /sys/devices/system/cpu/online should succeed");
                assert!(!online.trim().is_empty());
            }

            let cgroup = std::fs::read_to_string("/proc/self/cgroup")
                .expect("read of /proc/self/cgroup should succeed");
            assert!(!cgroup.is_empty());

            let mountinfo = std::fs::read_to_string("/proc/self/mountinfo")
                .expect("read of /proc/self/mountinfo should succeed");
            assert!(!mountinfo.is_empty());

            if Path::new("/sys/fs/cgroup/cgroup.controllers").exists() {
                std::fs::read_to_string("/sys/fs/cgroup/cgroup.controllers")
                    .expect("read of file under /sys/fs/cgroup should succeed");
            }

            if Path::new("/sys/fs/cgroup").is_dir() {
                let err = std::fs::read_dir("/sys/fs/cgroup")
                    .expect_err("listing /sys/fs/cgroup must remain denied");
                assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
            }
            return;
        }

        // Isolate state/, tmp/, and denied.txt as siblings under a dedicated root
        // and pass TMPDIR=<root>/tmp so state_dir and TMPDIR rules are verified
        // independently and denied.txt is outside both.
        let root = TestDir::new();
        let state_dir = root.join("state");
        let tmp_dir = root.join("tmp");
        let denied_file = root.join("denied.txt");
        std::fs::create_dir_all(&state_dir).unwrap();
        std::fs::create_dir_all(&tmp_dir).unwrap();
        std::fs::write(&denied_file, b"secret").unwrap();

        run_in_subprocess(
            "landlock::tests::landlock_enforces_fs_boundaries",
            &[
                ("TMPDIR", tmp_dir.as_os_str()),
                ("TEST_STATE_DIR", state_dir.as_os_str()),
                ("TEST_DENIED_FILE", denied_file.as_os_str()),
            ],
        );
    }

    #[test]
    fn landlock_enforces_tcp_boundaries() {
        if std::env::var(HELPER_ENV).as_deref() == Ok("1") {
            let state_dir = PathBuf::from(std::env::var_os("TEST_STATE_DIR").unwrap());
            let allowed_port: u16 = std::env::var("TEST_ALLOWED_PORT").unwrap().parse().unwrap();
            let denied_port: u16 = std::env::var("TEST_DENIED_PORT").unwrap().parse().unwrap();

            // Reserve a free port right before confine() to minimize the TOCTOU window.
            let bind_probe = TcpListener::bind("127.0.0.1:0").unwrap();
            let bind_port = bind_probe.local_addr().unwrap().port();
            drop(bind_probe);

            confine(&state_dir, &[allowed_port], Some(bind_port)).expect("confine should succeed");

            TcpStream::connect(("127.0.0.1", allowed_port))
                .expect("connect to allowed TCP port should succeed");

            let err = TcpStream::connect(("127.0.0.1", denied_port))
                .expect_err("connect to disallowed TCP port must fail");
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);

            let bound = TcpListener::bind(("127.0.0.1", bind_port))
                .expect("bind to allowed TCP port should succeed");
            drop(bound);

            let err = TcpListener::bind(("127.0.0.1", 0))
                .expect_err("bind to unpermitted TCP port must fail");
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
            return;
        }

        let root = TestDir::new();
        let allowed_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let allowed_port = allowed_listener.local_addr().unwrap().port().to_string();
        let denied_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let denied_port = denied_listener.local_addr().unwrap().port().to_string();

        run_in_subprocess(
            "landlock::tests::landlock_enforces_tcp_boundaries",
            &[
                ("TEST_STATE_DIR", root.as_os_str()),
                ("TEST_ALLOWED_PORT", OsStr::new(&allowed_port)),
                ("TEST_DENIED_PORT", OsStr::new(&denied_port)),
            ],
        );
    }
}
