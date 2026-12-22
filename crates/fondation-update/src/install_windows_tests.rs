//! Windows: replacing programs that run. Each running program is a copy of this test binary
//! started on [`running_exe_child`], ended by closing its stdin (no timing). Failures that
//! Windows would only give by chance (a rename refused) come from an injected rename.

use std::io;
use std::os::windows::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

use fondation_platform::exe_swap::{UpdateLock, restore_missing};

use super::*;
use crate::install::{
    RollbackPoint, backup_path, cleanup_previous, install_binary, install_release,
    install_with_rollback, lock_updates, previous_schema, record_previous_schema, rollback,
    rollback_check,
};

/// Stays running (its image mapped, so Windows refuses to replace or delete it) until its
/// stdin closes.
#[test]
#[ignore = "child process of the Windows replacement tests"]
fn running_exe_child() {
    use std::io::Read;
    let mut sink = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut sink);
}

struct Running(Child);

impl Running {
    fn start(exe: &Path) -> Self {
        std::fs::copy(std::env::current_exe().unwrap(), exe).unwrap();
        let child = Command::new(exe)
            .args([
                "--exact",
                "install_windows::tests::running_exe_child",
                "--ignored",
                "--test-threads=1",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        Running(child)
    }

    fn stop(mut self) {
        drop(self.0.stdin.take());
        self.0.wait().unwrap();
    }
}

fn ok(_: &Path) -> Result<(), String> {
    Ok(())
}

fn names(dir: &Path) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| n != fondation_platform::exe_swap::UPDATE_LOCK_FILE)
        .collect();
    v.sort();
    v
}

fn read(p: &Path) -> Vec<u8> {
    std::fs::read(p).unwrap()
}

/// A rename that fails (sharing violation) for the listed `(from, to)` pairs.
fn failing_rename(fail: Vec<(PathBuf, PathBuf)>) -> impl Fn(&Path, &Path) -> io::Result<()> {
    move |from: &Path, to: &Path| {
        if fail.iter().any(|(f, t)| f == from && t == to) {
            Err(io::Error::from_raw_os_error(32))
        } else {
            std::fs::rename(from, to)
        }
    }
}

/// `fondationd.exe` v1 and `fondationd-launcher.exe` v1 updated once to v2 (schema 7), so a
/// `.previous` of both and a schema exist: the "older" rollback point of the tests below.
fn updated_once(dir: &Path) -> (PathBuf, PathBuf) {
    let exe = dir.join("fondationd.exe");
    let launcher = dir.join("fondationd-launcher.exe");
    std::fs::write(&exe, b"daemon v1").unwrap();
    std::fs::write(&launcher, b"launcher v1").unwrap();
    install_programs(
        &[(&exe, b"daemon v2"), (&launcher, b"launcher v2")],
        Some(7),
        &ok,
    )
    .unwrap();
    (exe, launcher)
}

/// The rollback point left by [`updated_once`], unchanged.
fn assert_rollback_point_kept(exe: &Path, launcher: &Path) {
    assert_eq!(read(&backup_path(exe)), b"daemon v1");
    assert_eq!(read(&backup_path(launcher)), b"launcher v1");
    assert_eq!(previous_schema(exe), Some(7));
}

#[test]
fn replace_running_exe_windows() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("fondationd.exe");
    let running = Running::start(&exe);
    install_binary(&exe, b"new").unwrap();
    assert_eq!(read(&exe), b"new");
    let old = dir.path().join("fondationd.old.exe");
    assert!(old.is_file());
    // Still running: the cleanup leaves it.
    assert!(cleanup_previous(dir.path()).is_empty());
    assert!(old.is_file());
    running.stop();
    assert_eq!(cleanup_previous(dir.path()), vec![old.clone()]);
    assert!(!old.exists());
    assert_eq!(names(dir.path()), ["fondationd.exe"]);
}

#[test]
fn a_second_update_while_the_old_one_still_runs() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("fondationd.exe");
    let running = Running::start(&exe);
    install_with_rollback(&exe, b"v2", &ok).unwrap();
    // v1 still runs as fondationd.old.exe: v2 moves aside to the next free name.
    install_with_rollback(&exe, b"v3", &ok).unwrap();
    assert_eq!(read(&exe), b"v3");
    assert_eq!(
        names(dir.path()),
        [
            "fondationd.exe",
            "fondationd.exe.previous",
            "fondationd.old.1.exe",
            "fondationd.old.exe",
        ]
    );
    assert_eq!(read(&dir.path().join("fondationd.old.1.exe")), b"v2");
    assert_eq!(
        read(&backup_path(&exe)),
        b"v2",
        "the rollback keeps the version just replaced"
    );
    running.stop();
    cleanup_previous(dir.path());
    assert!(!dir.path().join("fondationd.old.exe").exists());
    assert!(!dir.path().join("fondationd.old.1.exe").exists());
}

/// A daemon and its launcher, both running, in `dir`.
fn installed_pair(dir: &Path) -> (PathBuf, PathBuf, Running, Running) {
    let exe = dir.join("fondationd.exe");
    let launcher = dir.join("fondationd-launcher.exe");
    let d = Running::start(&exe);
    let l = Running::start(&launcher);
    (exe, launcher, d, l)
}

#[test]
fn both_programs_are_replaced_as_one() {
    let dir = tempfile::tempdir().unwrap();
    let (exe, launcher, d, l) = installed_pair(dir.path());
    let daemon_v1 = read(&exe);
    let launcher_v1 = read(&launcher);
    install_programs(
        &[(&exe, b"daemon v2"), (&launcher, b"launcher v2")],
        Some(3),
        &ok,
    )
    .unwrap();
    assert_eq!(read(&exe), b"daemon v2");
    assert_eq!(read(&launcher), b"launcher v2");
    assert_eq!(read(&backup_path(&exe)), daemon_v1);
    assert_eq!(read(&backup_path(&launcher)), launcher_v1);
    assert_eq!(previous_schema(&exe), Some(3));
    assert!(dir.path().join("fondationd.old.exe").is_file());
    assert!(dir.path().join("fondationd-launcher.old.exe").is_file());
    // The rollback puts both back, while both old ones still run.
    assert_eq!(rollback(&exe).unwrap(), None);
    assert_eq!(read(&exe), daemon_v1);
    assert_eq!(read(&launcher), launcher_v1);
    assert!(!backup_path(&exe).exists());
    assert!(!backup_path(&launcher).exists());
    assert_eq!(previous_schema(&exe), None);
    d.stop();
    l.stop();
    cleanup_previous(dir.path());
    assert_eq!(
        names(dir.path()),
        ["fondationd-launcher.exe", "fondationd.exe"]
    );
}

#[test]
fn both_are_restored_when_the_second_one_fails() {
    let dir = tempfile::tempdir().unwrap();
    let (exe, launcher, d, l) = installed_pair(dir.path());
    let daemon_v1 = read(&exe);
    let launcher_v1 = read(&launcher);
    // Opened without delete sharing: the launcher cannot be moved aside.
    let hold = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(0x1)
        .open(&launcher)
        .unwrap();
    let err = install_programs(
        &[(&exe, b"daemon v2"), (&launcher, b"launcher v2")],
        None,
        &ok,
    )
    .unwrap_err();
    assert!(err.contains("fondationd-launcher.exe"), "{err}");
    assert!(err.contains("previous version was restored"), "{err}");
    drop(hold);
    assert_eq!(read(&exe), daemon_v1);
    assert_eq!(read(&launcher), launcher_v1);
    d.stop();
    l.stop();
    cleanup_previous(dir.path());
    assert_eq!(
        names(dir.path()),
        ["fondationd-launcher.exe", "fondationd.exe"]
    );
}

#[test]
fn both_are_restored_when_the_installed_daemon_fails_its_check() {
    let dir = tempfile::tempdir().unwrap();
    let (exe, launcher, d, l) = installed_pair(dir.path());
    let daemon_v1 = read(&exe);
    let launcher_v1 = read(&launcher);
    let exe_c = exe.clone();
    let health = move |p: &Path| {
        if p == exe_c {
            Err("crash on start".to_string())
        } else {
            Ok(())
        }
    };
    let err = install_programs(
        &[(&exe, b"daemon v2"), (&launcher, b"launcher v2")],
        None,
        &health,
    )
    .unwrap_err();
    assert!(err.contains("previous version was restored"), "{err}");
    assert!(err.contains("crash on start"), "{err}");
    assert_eq!(read(&exe), daemon_v1);
    assert_eq!(read(&launcher), launcher_v1);
    d.stop();
    l.stop();
    cleanup_previous(dir.path());
    assert_eq!(
        names(dir.path()),
        ["fondationd-launcher.exe", "fondationd.exe"]
    );
}

/// Item 1: the new launcher cannot be moved in, and the current one cannot be moved back: the
/// folder is broken and the message says so, with the copy to rename by hand. The older
/// rollback point stays.
#[test]
fn a_swap_that_cannot_be_undone_says_the_folder_is_broken() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, launcher) = updated_once(d);
    let tmp = d.join("fondationd-launcher.update-tmp.exe");
    let old = d.join("fondationd-launcher.old.exe");
    let rename = failing_rename(vec![(tmp, launcher.clone()), (old, launcher.clone())]);
    let err = install_programs_with(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &ok,
        &rename,
    )
    .unwrap_err();
    assert!(!err.contains("previous version was restored"), "{err}");
    assert!(err.contains("fondationd-launcher.exe is missing"), "{err}");
    assert!(err.contains("fondationd-launcher.old.exe"), "{err}");
    assert!(err.contains("by hand"), "{err}");
    assert!(!launcher.exists());
    // The daemon went back, and both older `.previous` with their schema are as they were.
    assert_eq!(read(&exe), b"daemon v2");
    assert_rollback_point_kept(&exe, &launcher);
    // The same repair as the launcher's and `fondationd up`'s puts it back.
    restore_missing(d, "fondationd-launcher.exe").unwrap();
    assert_eq!(read(&launcher), b"launcher v2");
}

/// Item 2: a failed update leaves the older `.previous` and its schema exactly as they were.
#[test]
fn a_failed_update_keeps_the_older_rollback_point() {
    let dir = tempfile::tempdir().unwrap();
    let (exe, launcher) = updated_once(dir.path());
    // Fails after both programs were swapped.
    let exe_c = exe.clone();
    let health = move |p: &Path| {
        if p == exe_c {
            Err("crash on start".to_string())
        } else {
            Ok(())
        }
    };
    let err = install_programs(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &health,
    )
    .unwrap_err();
    assert!(err.contains("previous version was restored"), "{err}");
    assert_eq!(read(&exe), b"daemon v2");
    assert_eq!(read(&launcher), b"launcher v2");
    assert_rollback_point_kept(&exe, &launcher);
    // Fails before any swap (the pre-check).
    let err = install_programs(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &|_| Err("boom".into()),
    )
    .unwrap_err();
    assert!(err.contains("not installed"), "{err}");
    assert_rollback_point_kept(&exe, &launcher);
    // Fails at the second swap.
    let rename = failing_rename(vec![(
        dir.path().join("fondationd-launcher.update-tmp.exe"),
        launcher.clone(),
    )]);
    let err = install_programs_with(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &ok,
        &rename,
    )
    .unwrap_err();
    assert!(err.contains("previous version was restored"), "{err}");
    assert_rollback_point_kept(&exe, &launcher);
    // Nothing temporary is left.
    assert_eq!(
        names(dir.path()),
        [
            "fondationd-launcher.exe",
            "fondationd-launcher.exe.previous",
            "fondationd.exe",
            "fondationd.exe.previous",
            "fondationd.exe.previous.schema",
        ]
    );
    // A successful update moves the rollback point and its schema together.
    install_programs(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &ok,
    )
    .unwrap();
    assert_eq!(read(&backup_path(&exe)), b"daemon v2");
    assert_eq!(read(&backup_path(&launcher)), b"launcher v2");
    assert_eq!(previous_schema(&exe), Some(8));
    // Without a schema, none is left next to the new `.previous`.
    install_programs(&[(&exe, b"daemon v4")], None, &ok).unwrap();
    assert_eq!(previous_schema(&exe), None);
}

/// The undo itself fails (the new daemon cannot be moved back out): the folder state is told.
#[test]
fn an_undo_that_fails_is_reported() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, launcher) = updated_once(d);
    let rename = failing_rename(vec![
        (
            d.join("fondationd-launcher.update-tmp.exe"),
            launcher.clone(),
        ),
        (exe.clone(), d.join("fondationd.update-tmp.exe")),
    ]);
    let err = install_programs_with(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &ok,
        &rename,
    )
    .unwrap_err();
    assert!(!err.contains("previous version was restored"), "{err}");
    assert!(err.contains("by hand"), "{err}");
    assert!(
        err.contains("fondationd.exe could not be moved back"),
        "{err}"
    );
    // The new daemon stays in place (it passed its first check), the launcher is the old one.
    assert_eq!(read(&exe), b"daemon v3");
    assert_eq!(read(&launcher), b"launcher v2");
    assert_rollback_point_kept(&exe, &launcher);
}

/// Round 2, item 3: the second branch of `undo`: the new daemon goes back out, but the running
/// copy cannot be renamed back in its place.
#[test]
fn an_undo_that_cannot_put_the_running_copy_back_says_what_to_rename() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, launcher) = updated_once(d);
    let rename = failing_rename(vec![(d.join("fondationd.old.exe"), exe.clone())]);
    let exe_c = exe.clone();
    let health = move |p: &Path| {
        if p == exe_c {
            Err("crash on start".to_string())
        } else {
            Ok(())
        }
    };
    let err = install_programs_with(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &health,
        &rename,
    )
    .unwrap_err();
    assert!(
        err.contains("fondationd.exe is missing: rename fondationd.old.exe to fondationd.exe"),
        "{err}"
    );
    assert!(err.contains("by hand"), "{err}");
    assert!(!err.contains("previous version was restored"), "{err}");
    assert!(!exe.exists());
    assert_eq!(read(&d.join("fondationd.old.exe")), b"daemon v2");
    assert_eq!(read(&launcher), b"launcher v2");
    assert_rollback_point_kept(&exe, &launcher);
}

/// The update after [`updated_once`], to v3 with schema 8, its commit failing on `fail`.
fn commit_failing_on(d: &Path, fail: Vec<(PathBuf, PathBuf)>) -> (PathBuf, PathBuf, String) {
    let exe = d.join("fondationd.exe");
    let launcher = d.join("fondationd-launcher.exe");
    let rename = failing_rename(fail);
    let warning = install_programs_with(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &ok,
        &rename,
    )
    .unwrap()
    .warning()
    .expect("a warning");
    // The update itself is installed.
    assert_eq!(read(&exe), b"daemon v3");
    assert_eq!(read(&launcher), b"launcher v3");
    (exe, launcher, warning)
}

/// No rollback point at all: no `.previous` of either program, no schema, nothing staged.
fn assert_no_rollback_point(exe: &Path, launcher: &Path) {
    assert!(!backup_path(exe).exists());
    assert!(!backup_path(launcher).exists());
    assert_eq!(previous_schema(exe), None);
    let left: Vec<String> = names(exe.parent().unwrap())
        .into_iter()
        .filter(|n| n.ends_with(".tmp"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

/// Round 2, item 2: the commit fails on the launcher's copy, its first step: the older set
/// stays whole, and the text says the rollback goes back to it.
#[test]
fn a_commit_failing_on_its_first_step_keeps_the_older_set() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    updated_once(d);
    let (exe, launcher, warning) = commit_failing_on(
        d,
        vec![(
            d.join("fondationd-launcher.exe.previous.tmp"),
            d.join("fondationd-launcher.exe.previous"),
        )],
    );
    assert_rollback_point_kept(&exe, &launcher);
    assert!(
        warning.contains("version kept by the update before"),
        "{warning}"
    );
    let left: Vec<String> = names(d)
        .into_iter()
        .filter(|n| n.ends_with(".tmp"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

/// Round 2, item 2: the daemon's copy, then the schema, fail after the launcher's copy was
/// moved: what no longer matches goes, and the text says no rollback is possible.
#[test]
fn a_commit_failing_after_its_first_step_leaves_no_rollback_point() {
    for fail in [
        ("fondationd.exe.previous.tmp", "fondationd.exe.previous"),
        (
            "fondationd.exe.previous.schema.tmp",
            "fondationd.exe.previous.schema",
        ),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        updated_once(d);
        let (exe, launcher, warning) = commit_failing_on(d, vec![(d.join(fail.0), d.join(fail.1))]);
        assert_no_rollback_point(&exe, &launcher);
        assert!(
            warning.contains("no rollback is possible"),
            "{fail:?}: {warning}"
        );
        assert_eq!(
            rollback_check(&exe).unwrap_err(),
            "No previous version is kept next to this binary."
        );
    }
}

/// Round 3, item 1: the commit fails on the daemon's copy, and the daemon's older `.previous`
/// can be neither removed nor renamed aside (held open): it stays with its own schema, and is
/// what the rollback restores; the launcher's new copy goes.
#[test]
fn a_daemon_copy_that_cannot_be_dropped_keeps_its_own_schema() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, launcher) = updated_once(d);
    let hold = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(0x1)
        .open(backup_path(&exe))
        .unwrap();
    let rename = failing_rename(vec![(
        d.join("fondationd.exe.previous.tmp"),
        backup_path(&exe),
    )]);
    let warning = install_programs_with(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &ok,
        &rename,
    )
    .unwrap()
    .warning()
    .expect("a warning");
    drop(hold);
    assert_eq!(read(&backup_path(&exe)), b"daemon v1");
    assert_eq!(previous_schema(&exe), Some(7), "{warning}");
    assert!(!backup_path(&launcher).exists());
    assert!(
        warning.contains("version kept by the update before"),
        "{warning}"
    );
    rollback_check(&exe).unwrap();
}

/// Round 3, item 1: on Windows the rollback refuses a daemon `.previous` without a schema
/// record, or with the record of another binary.
#[test]
fn the_rollback_refuses_a_previous_without_its_own_schema() {
    let dir = tempfile::tempdir().unwrap();
    let (exe, _) = updated_once(dir.path());
    rollback_check(&exe).unwrap();
    // The record names another binary than the one kept.
    std::fs::write(backup_path(&exe), b"daemon from elsewhere").unwrap();
    let err = rollback_check(&exe).unwrap_err();
    assert!(err.contains("schema"), "{err}");
    assert!(err.contains("Nothing was changed"), "{err}");
    // No record at all.
    std::fs::remove_file(dir.path().join("fondationd.exe.previous.schema")).unwrap();
    let err = rollback_check(&exe).unwrap_err();
    assert!(err.contains("schema"), "{err}");
    assert_eq!(read(&dir.path().join("fondationd.exe")), b"daemon v2");
}

/// Round 2, item 2: a first update whose commit fails at once has no older set to keep.
#[test]
fn a_first_update_whose_commit_fails_says_no_rollback_is_possible() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let exe = d.join("fondationd.exe");
    let launcher = d.join("fondationd-launcher.exe");
    std::fs::write(&exe, b"daemon v1").unwrap();
    std::fs::write(&launcher, b"launcher v1").unwrap();
    let rename = failing_rename(vec![(
        d.join("fondationd-launcher.exe.previous.tmp"),
        d.join("fondationd-launcher.exe.previous"),
    )]);
    let warning = install_programs_with(
        &[(&exe, b"daemon v2"), (&launcher, b"launcher v2")],
        Some(7),
        &ok,
        &rename,
    )
    .unwrap()
    .warning()
    .unwrap();
    assert_no_rollback_point(&exe, &launcher);
    assert!(warning.contains("no rollback is possible"), "{warning}");
}

/// Item 3: the rollback is checked before anything moves: a previous version must exist, and
/// both programs must be movable.
#[test]
fn the_rollback_check_runs_before_anything_moves() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("fondationd.exe");
    std::fs::write(&exe, b"v1").unwrap();
    assert_eq!(
        rollback_check(&exe).unwrap_err(),
        "No previous version is kept next to this binary."
    );
    let (exe, launcher) = updated_once(dir.path());
    rollback_check(&exe).unwrap();
    let hold = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(0x1)
        .open(&launcher)
        .unwrap();
    let err = rollback_check(&exe).unwrap_err();
    assert!(err.contains("fondationd-launcher.exe"), "{err}");
    drop(hold);
    assert_eq!(read(&exe), b"daemon v2");
}

/// Item 3: a stop between the two renames of the rollback, the repair of the missing program,
/// then the same rollback again ends at the previous version.
#[test]
fn a_rollback_stopped_halfway_finishes_when_run_again() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, launcher) = updated_once(d);
    // The rollback moved the daemon aside, then the machine stopped.
    std::fs::rename(&exe, d.join("fondationd.old.exe")).unwrap();
    assert!(restore_missing(d, "fondationd.exe").unwrap().is_some());
    assert!(exe.is_file());
    rollback_check(&exe).unwrap();
    assert_eq!(rollback(&exe).unwrap(), None);
    assert_eq!(read(&exe), b"daemon v1");
    assert_eq!(read(&launcher), b"launcher v1");
    assert_eq!(previous_schema(&exe), None);
}

/// The second program of a rollback cannot be moved: the first goes back to where it was.
#[test]
fn a_rollback_whose_second_program_cannot_move_changes_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, launcher) = updated_once(d);
    let rename = failing_rename(vec![(
        launcher.clone(),
        d.join("fondationd-launcher.old.exe"),
    )]);
    let err = rollback_programs_with(&[&exe, &launcher], &rename).unwrap_err();
    assert!(err.contains("the programs were left as they were"), "{err}");
    assert_eq!(read(&exe), b"daemon v2");
    assert_eq!(read(&launcher), b"launcher v2");
    assert_rollback_point_kept(&exe, &launcher);
    // And when the first cannot go back either, the message says what to fix.
    let rename = failing_rename(vec![
        (launcher.clone(), d.join("fondationd-launcher.old.exe")),
        (exe.clone(), backup_path(&exe)),
    ]);
    let err = rollback_programs_with(&[&exe, &launcher], &rename).unwrap_err();
    assert!(err.contains("by hand"), "{err}");
}

/// Item 7: without a launcher `.previous`, the rollback says the launcher was left as it is.
#[test]
fn a_rollback_without_a_launcher_copy_says_so() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("fondationd.exe");
    std::fs::write(&exe, b"v1").unwrap();
    std::fs::write(dir.path().join("fondationd-launcher.exe"), b"l").unwrap();
    install_programs(&[(&exe, b"v2")], Some(1), &ok).unwrap();
    let note = rollback(&exe).unwrap().unwrap();
    assert!(
        note.contains("fondationd-launcher.exe") && note.contains("left as it is"),
        "{note}"
    );
    assert_eq!(read(&exe), b"v1");
}

/// Item 4: one update at a time in a folder.
#[test]
fn a_second_update_waits_for_the_first() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("fondationd.exe");
    let first = lock_updates(&exe).unwrap();
    let err = lock_updates(&exe).unwrap_err();
    assert!(err.contains("Another update"), "{err}");
    // The daemon's cleanup leaves an update in progress alone.
    std::fs::write(dir.path().join("fondationd.update-tmp.exe"), b"x").unwrap();
    assert!(cleanup_previous(dir.path()).is_empty());
    drop(first);
    assert!(UpdateLock::try_acquire(dir.path()).unwrap().is_some());
    assert_eq!(cleanup_previous(dir.path()).len(), 1);
}

#[test]
fn a_release_archive_installs_both_programs() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("fondationd.exe");
    std::fs::write(&exe, b"d1").unwrap();
    let mut w = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    for (name, bytes) in [
        ("fondationd.exe", &b"d2"[..]),
        ("fondationd-launcher.exe", b"l2"),
        ("README.md", b"r"),
    ] {
        use std::io::Write;
        w.start_file(name, zip::write::SimpleFileOptions::default())
            .unwrap();
        w.write_all(bytes).unwrap();
    }
    let zip = w.finish().unwrap().into_inner();
    assert_eq!(
        install_release(&exe, &zip, 5, "0.2.0", &ok).unwrap(),
        RollbackPoint::Complete
    );
    // An update of this code always leaves a record naming its `.previous`, with its version.
    rollback_check(&exe).unwrap();
    let record =
        std::fs::read_to_string(dir.path().join("fondationd.exe.previous.schema")).unwrap();
    assert!(record.starts_with("5\nsha256 "), "{record}");
    assert!(record.ends_with("version 0.2.0\n"), "{record}");
    assert_eq!(read(&exe), b"d2");
    assert_eq!(read(&dir.path().join("fondationd-launcher.exe")), b"l2");
    assert_eq!(previous_schema(&exe), Some(5));
    // A broken archive changes nothing.
    assert!(install_release(&exe, b"not a zip", 6, "0.2.0", &ok).is_err());
    assert_eq!(read(&exe), b"d2");
    assert_eq!(previous_schema(&exe), Some(5));
    // `record_previous_schema` still writes the file the rollback reads.
    record_previous_schema(&exe, 9).unwrap();
    assert_eq!(previous_schema(&exe), Some(9));
}

/// A stop between the move of the new `.previous` and the move of its record: the next start
/// puts the waiting record in place, since it names that very file.
#[test]
fn a_waiting_record_of_this_previous_is_put_in_place_at_the_next_start() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, _) = updated_once(d);
    // The update to v3 moved its copy of v2 to `.previous`, then the machine stopped.
    std::fs::write(backup_path(&exe), b"daemon v2").unwrap();
    let waiting = d.join("fondationd.exe.previous.schema.tmp");
    let text = record_text(8, &backup_path(&exe), Some("0.3.0")).unwrap();
    std::fs::write(&waiting, text).unwrap();
    assert!(rollback_check(&exe).is_err());
    cleanup_previous(d);
    assert!(!waiting.exists());
    assert_eq!(previous_schema(&exe), Some(8));
    rollback_check(&exe).unwrap();
}

/// A waiting record that names another file is removed, never put in place.
#[test]
fn a_waiting_record_of_another_file_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, _) = updated_once(d);
    let waiting = d.join("fondationd.exe.previous.schema.tmp");
    std::fs::write(&waiting, "8\nsha256 00\n").unwrap();
    cleanup_previous(d);
    assert!(!waiting.exists());
    assert_eq!(previous_schema(&exe), Some(7));
    rollback_check(&exe).unwrap();
}

/// The older `.previous` cannot be read just now (held without read sharing) when the commit
/// fails before anything moved: the older rollback point is kept, not dropped as a mismatch.
#[test]
fn an_older_previous_that_cannot_be_read_now_is_kept() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (exe, launcher) = updated_once(d);
    let hold = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(0x4)
        .open(backup_path(&exe))
        .unwrap();
    let rename = failing_rename(vec![(
        d.join("fondationd-launcher.exe.previous.tmp"),
        backup_path(&launcher),
    )]);
    let point = install_programs_with(
        &[(&exe, b"daemon v3"), (&launcher, b"launcher v3")],
        Some(8),
        &ok,
        &rename,
    )
    .unwrap();
    drop(hold);
    assert!(matches!(point, RollbackPoint::Older { .. }), "{point:?}");
    assert_rollback_point_kept(&exe, &launcher);
    rollback_check(&exe).unwrap();
}

/// Without a schema the new `.previous` has no record, so the install says no rollback is
/// possible instead of a complete rollback point.
#[test]
fn an_install_without_a_schema_says_no_rollback_is_possible() {
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("fondationd.exe");
    std::fs::write(&exe, b"v1").unwrap();
    let point = install_programs(&[(&exe, b"v2")], None, &ok).unwrap();
    let warning = point.warning().expect("a warning");
    assert!(warning.contains("no rollback is possible"), "{warning}");
    assert!(rollback_check(&exe).is_err());
}

/// Only a file held by another process (sharing or lock violation, or access denied on a file
/// that is there) is "cannot be read now"; a corrupt record or a folder in place of the
/// `.previous` is a mismatch.
#[test]
fn only_a_held_file_cannot_be_read_now() {
    let dir = tempfile::tempdir().unwrap();
    let (exe, _) = updated_once(dir.path());
    assert!(record_check(&exe).is_ok());
    let hold = std::fs::OpenOptions::new()
        .read(true)
        .share_mode(0x4)
        .open(backup_path(&exe))
        .unwrap();
    assert!(matches!(
        record_check(&exe),
        Err(RecordProblem::Unreadable(_))
    ));
    drop(hold);
    // A record that is not UTF-8.
    let record = dir.path().join("fondationd.exe.previous.schema");
    let good = std::fs::read(&record).unwrap();
    std::fs::write(&record, [0xff, 0xfe, 0x00, 0x37]).unwrap();
    assert!(matches!(
        record_check(&exe),
        Err(RecordProblem::Mismatch(_))
    ));
    std::fs::write(&record, good).unwrap();
    // A folder where the `.previous` should be.
    std::fs::remove_file(backup_path(&exe)).unwrap();
    std::fs::create_dir(backup_path(&exe)).unwrap();
    assert!(matches!(
        record_check(&exe),
        Err(RecordProblem::Mismatch(_))
    ));
}
