//! OS-specific code shared by the daemon crates. Callers use these instead of their own Unix
//! helpers:
//! - files: data paths, paths from outside (`drive_path`), owner-only secret files, file
//!   identity, links and their copies (`fs_link`);
//! - programs: the script shell, the lines a program writes, PATH-style lists, process trees, the
//!   process list;
//! - the daemon itself: what it agrees on with its launcher (`daemon`), the logon service
//!   (`service`), the replacement of a running program (`exe_swap`).

pub mod daemon;
pub mod drive_path;
pub mod exe_swap;
pub mod fs_identity;
pub mod fs_link;
pub mod lines;
pub mod path_list;
pub mod paths;
pub mod proc_list;
pub mod process;
pub mod secret_file;
pub mod service;
pub mod shell;
#[cfg(any(test, feature = "test-support"))]
pub mod test_support;

/// The machine this daemon runs on, in a text a user or a model reads: `Mac`, `PC` on Windows.
/// A literal, so it goes in `concat!`.
#[cfg(not(windows))]
#[macro_export]
macro_rules! host_word {
    () => {
        "Mac"
    };
}
#[cfg(windows)]
#[macro_export]
macro_rules! host_word {
    () => {
        "PC"
    };
}

#[cfg(unix)]
mod unix;
#[cfg(windows)]
mod windows;
