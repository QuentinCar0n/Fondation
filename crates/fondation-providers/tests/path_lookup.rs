//! Windows: the agent lookup never searches the current folder through an empty or relative
//! `PATH` entry. Its own test binary: it changes `PATH` and the current folder of the process.
#![cfg(windows)]

#[test]
fn relative_path_entries_are_not_searched() {
    let tmp = tempfile::tempdir().unwrap();
    let (cwd, bin) = (tmp.path().join("repo"), tmp.path().join("bin"));
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::create_dir_all(&bin).unwrap();
    let name = "fondation-zz-path-probe";
    std::fs::write(cwd.join(format!("{name}.exe")), "").unwrap();
    std::fs::create_dir_all(cwd.join("tools")).unwrap();
    std::fs::write(cwd.join("tools").join(format!("{name}.exe")), "").unwrap();
    std::env::set_current_dir(&cwd).unwrap();
    // SAFETY: the only test of this binary.
    unsafe { std::env::set_var("PATH", ";;.;tools;") };
    assert_eq!(fondation_providers::resolve_binary(name), None);
    unsafe { std::env::set_var("PATH", format!(";;.;tools;{}", bin.display())) };
    std::fs::write(bin.join(format!("{name}.exe")), "").unwrap();
    assert_eq!(
        fondation_providers::resolve_binary(name),
        Some(bin.join(format!("{name}.exe")))
    );
}
