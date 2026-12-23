//! Programs installed on Windows are found by their Windows names, wherever the daemon looks for
//! them. Alone in its test binary: it changes `PATH` for the whole process.
#![cfg(windows)]

use fondation_remote::device_connectors::password_sources::find_op;
use fondation_remote::github_app::{Credential, fallback_credential};

#[test]
fn op_and_gh_are_found_with_their_windows_names() {
    let dir = tempfile::tempdir().unwrap();
    // SAFETY: the only test of this binary; nothing else reads the environment.
    unsafe {
        for name in ["GH_TOKEN", "GITHUB_TOKEN", "FONDATION_OP_PATH"] {
            std::env::remove_var(name);
        }
        std::env::set_var("PATH", dir.path());
    }
    // The extensionless file is what npm installs beside a `.cmd`: a `sh` script.
    std::fs::write(dir.path().join("op"), "#!/bin/sh\n").unwrap();
    std::fs::write(dir.path().join("gh"), "#!/bin/sh\n").unwrap();
    assert_eq!(find_op(), None);
    assert!(matches!(fallback_credential(), Credential::None));
    let op = dir.path().join("op.exe");
    std::fs::write(&op, b"").unwrap();
    std::fs::write(dir.path().join("gh.exe"), b"").unwrap();
    assert_eq!(find_op(), Some(op));
    assert!(matches!(fallback_credential(), Credential::GhCli));
}
