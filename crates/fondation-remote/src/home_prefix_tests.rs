//! Windows: `~\` typed paths expand under the home folder (sites whose own file has no room
//! for more tests).

/// The host folder browser takes `~\code`.
#[test]
fn browse_takes_a_windows_home_prefix() {
    let home = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(home.path().join("code").join("app")).unwrap();
    let listing = crate::browse::browse_dir(home.path(), Some(r"~\code"), &[]);
    assert!(listing.exists, "{:?}", listing.path);
    let names: Vec<&str> = listing.entries.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names, ["app"]);
}
