use std::{
    io,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result};
use landlock::{
    ABI, Access, AccessFs, AccessNet, BitFlags, CompatLevel, Compatible, NetPort, PathBeneath,
    PathFd, PathFdError, Ruleset, RulesetAttr, RulesetCreated, RulesetCreatedAttr, Scope,
};

// Highest ABI supported by landlock crate 0.4.
pub const TARGET_ABI: ABI = ABI::V10;

#[derive(Default)]
pub struct LandlockPolicy {
    pub rw_dirs: Vec<PathBuf>,
    pub unix_connect_dirs: Vec<PathBuf>,
    pub connect_tcp_ports: Vec<u16>,
    pub bind_tcp_port: Option<u16>,
    pub include_runtime_ro: bool,
}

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

/// Apply Landlock confinement to the calling thread.
/// Must be called before starting any multi-threaded runtime (e.g. Tokio)
/// so spawned worker threads inherit the domain.
pub fn confine(policy: &LandlockPolicy) -> Result<()> {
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

    for dir in &policy.rw_dirs {
        let fd = PathFd::new(dir)
            .with_context(|| format!("open rw directory for Landlock: {}", dir.display()))?;
        ruleset = ruleset
            .add_rule(PathBeneath::new(fd, rw_noexec))
            .with_context(|| format!("add Landlock rw rule for {}", dir.display()))?;
    }

    for dir in &policy.unix_connect_dirs {
        let fd = PathFd::new(dir).with_context(|| {
            format!("open Unix socket directory for Landlock: {}", dir.display())
        })?;
        ruleset = ruleset
            .add_rule(PathBeneath::new(fd, AccessFs::ResolveUnix))
            .with_context(|| format!("add Landlock ResolveUnix rule for {}", dir.display()))?;
    }

    if policy.include_runtime_ro {
        // tzdata/locales live under /nix/store (TLS roots are loaded before confine).
        ruleset = add_optional_path_rule(ruleset, Path::new("/nix/store"), ro_noexec)?;

        // SQLite's unixRandomness opens /dev/urandom, glibc's __get_nprocs() reads
        // /sys/devices/system/cpu/online, and deadpool::managed::PoolBuilder::new
        // unconditionally evaluates PoolConfig::default() -> available_parallelism()
        // even when SqliteStoreConfig overrides pool_max_size, which reads
        // /proc/self/{cgroup,mountinfo} and cgroup CPU quota files after confinement.
        for ro_file in [
            "/dev/urandom",
            "/sys/devices/system/cpu/online",
            "/proc/self/cgroup",
            "/proc/self/mountinfo",
        ] {
            ruleset =
                add_optional_path_rule(ruleset, Path::new(ro_file), AccessFs::ReadFile.into())?;
        }
        // File reads only (no ReadDir); ProtectControlGroups="private" isolates this subtree.
        ruleset = add_optional_path_rule(
            ruleset,
            Path::new("/sys/fs/cgroup"),
            AccessFs::ReadFile.into(),
        )?;
    }

    for &port in &policy.connect_tcp_ports {
        ruleset = ruleset
            .add_rule(NetPort::new(port, AccessNet::ConnectTcp))
            .with_context(|| format!("add Landlock TCP connect rule for port {port}"))?;
    }

    if let Some(port) = policy.bind_tcp_port {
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
        os::unix::net::{UnixListener, UnixStream},
        path::PathBuf,
        process::Command,
    };

    use super::*;
    use crate::test_support::TestDir;

    const HELPER_ENV: &str = "BOT_IPC_LANDLOCK_HELPER";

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
    fn landlock_enforces_fs_and_unix_socket_boundaries() {
        if std::env::var(HELPER_ENV).as_deref() == Ok("1") {
            let state_dir = PathBuf::from(std::env::var_os("TEST_STATE_DIR").unwrap());
            let denied_file = PathBuf::from(std::env::var_os("TEST_DENIED_FILE").unwrap());
            let allowed_sock_dir =
                PathBuf::from(std::env::var_os("TEST_ALLOWED_SOCK_DIR").unwrap());
            let denied_sock = PathBuf::from(std::env::var_os("TEST_DENIED_SOCK").unwrap());

            confine(&LandlockPolicy {
                rw_dirs: vec![state_dir.clone(), std::env::temp_dir()],
                unix_connect_dirs: vec![allowed_sock_dir.clone()],
                connect_tcp_ports: vec![],
                bind_tcp_port: None,
                include_runtime_ro: true,
            })
            .expect("confine should succeed");

            let state_file = state_dir.join("ok.txt");
            std::fs::write(&state_file, b"ok").expect("write inside state_dir should succeed");
            assert_eq!(std::fs::read(&state_file).unwrap(), b"ok");

            let err = std::fs::read(&denied_file).expect_err("read outside allowed dirs must fail");
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);

            UnixStream::connect(allowed_sock_dir.join("ok.sock"))
                .expect("connect to allowed Unix socket should succeed");

            let err = UnixStream::connect(&denied_sock)
                .expect_err("connect to disallowed Unix socket must fail");
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
            return;
        }

        let root = TestDir::new("bot-ipc-test");
        let state_dir = root.path().join("state");
        let tmp_dir = root.path().join("tmp");
        let denied_file = root.path().join("denied.txt");
        let allowed_sock_dir = root.path().join("allowed-sock");
        let denied_sock_dir = root.path().join("denied-sock");
        std::fs::create_dir_all(&state_dir).unwrap();
        std::fs::create_dir_all(&tmp_dir).unwrap();
        std::fs::create_dir_all(&allowed_sock_dir).unwrap();
        std::fs::create_dir_all(&denied_sock_dir).unwrap();
        std::fs::write(&denied_file, b"secret").unwrap();

        let _allowed_listener = UnixListener::bind(allowed_sock_dir.join("ok.sock")).unwrap();
        let denied_sock = denied_sock_dir.join("no.sock");
        let _denied_listener = UnixListener::bind(&denied_sock).unwrap();

        run_in_subprocess(
            "landlock::tests::landlock_enforces_fs_and_unix_socket_boundaries",
            &[
                ("TMPDIR", tmp_dir.as_os_str()),
                ("TEST_STATE_DIR", state_dir.as_os_str()),
                ("TEST_DENIED_FILE", denied_file.as_os_str()),
                ("TEST_ALLOWED_SOCK_DIR", allowed_sock_dir.as_os_str()),
                ("TEST_DENIED_SOCK", denied_sock.as_os_str()),
            ],
        );
    }

    #[test]
    fn landlock_enforces_tcp_boundaries() {
        if std::env::var(HELPER_ENV).as_deref() == Ok("1") {
            let state_dir = PathBuf::from(std::env::var_os("TEST_STATE_DIR").unwrap());
            let allowed_port: u16 = std::env::var("TEST_ALLOWED_PORT").unwrap().parse().unwrap();
            let denied_port: u16 = std::env::var("TEST_DENIED_PORT").unwrap().parse().unwrap();

            let bind_probe = TcpListener::bind("127.0.0.1:0").unwrap();
            let bind_port = bind_probe.local_addr().unwrap().port();
            drop(bind_probe);

            confine(&LandlockPolicy {
                rw_dirs: vec![state_dir],
                unix_connect_dirs: vec![],
                connect_tcp_ports: vec![allowed_port],
                bind_tcp_port: Some(bind_port),
                include_runtime_ro: true,
            })
            .expect("confine should succeed");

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

        let root = TestDir::new("bot-ipc-test");
        let allowed_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let allowed_port = allowed_listener.local_addr().unwrap().port().to_string();
        let denied_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let denied_port = denied_listener.local_addr().unwrap().port().to_string();

        run_in_subprocess(
            "landlock::tests::landlock_enforces_tcp_boundaries",
            &[
                ("TEST_STATE_DIR", root.path().as_os_str()),
                ("TEST_ALLOWED_PORT", OsStr::new(&allowed_port)),
                ("TEST_DENIED_PORT", OsStr::new(&denied_port)),
            ],
        );
    }
}
