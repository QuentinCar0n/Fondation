//! OS-specific code shared by the daemon crates: data paths, owner-only secret files, the
//! script shell and PATH-style lists. Callers use these instead of their own Unix helpers.

pub mod path_list;
pub mod paths;
pub mod process;
pub mod secret_file;
pub mod shell;

#[cfg(unix)]
mod unix;
#[cfg(windows)]
mod windows;
