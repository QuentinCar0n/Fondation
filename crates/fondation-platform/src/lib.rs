//! OS-specific code shared by the daemon crates: data paths, owner-only secret files, the
//! script shell, PATH-style lists, process trees and file identity. Callers use these instead
//! of their own Unix helpers.

pub mod daemon;
pub mod drive_path;
pub mod exe_swap;
pub mod fs_identity;
pub mod fs_link;
pub mod path_list;
pub mod paths;
pub mod process;
pub mod secret_file;
pub mod service;
pub mod shell;

#[cfg(unix)]
mod unix;
#[cfg(windows)]
mod windows;
