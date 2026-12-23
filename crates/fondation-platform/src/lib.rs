//! OS-specific code shared by the daemon crates: data paths, owner-only secret files, the
//! script shell, the lines a program writes, PATH-style lists, process trees, the process list and file identity. Callers use
//! these instead of their own Unix helpers.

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
