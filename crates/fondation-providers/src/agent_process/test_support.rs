//! Tests only (feature `test-support`, turned on by the dev-dependencies): fake agent CLIs
//! written in Python (`#!/usr/bin/env python3`), made startable as agent binaries.

use std::path::{Path, PathBuf};

/// How a Windows fake is started; Unix always runs the script through its shebang.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Launcher {
    /// `<path>.cmd`, a one-line wrapper `@"py.exe" -3 "%~dp0<name>" %*`.
    Wrapper,
    /// `<path>.cmd`, a standard npm shim: `node.exe` next to it (a copy of `python.exe`) runs
    /// `<name>.js` (the script).
    NpmShim,
    /// `<path>.cmd`, a batch file of two lines started through cmd.exe.
    PlainCmd,
}

/// [`install_script_fake_as`] with [`Launcher::Wrapper`].
pub fn install_script_fake(path: &Path) -> PathBuf {
    install_script_fake_as(path, Launcher::Wrapper)
}

/// Makes the Python fake CLI at `path` startable as an agent binary. Unix: mode 0755, once
/// nothing holds it open for writing. Windows:
/// a `<path>.cmd` of the given form; the agent lookup takes the `.cmd` when given `path`, as it
/// takes npm's `claude.cmd` for `claude`. Returns the file to start, for a caller without that
/// lookup.
pub fn install_script_fake_as(path: &Path, launcher: Launcher) -> PathBuf {
    #[cfg(unix)]
    {
        let _ = launcher;
        fondation_platform::test_support::make_script_startable(path);
        path.to_path_buf()
    }
    #[cfg(windows)]
    {
        let text = std::fs::read_to_string(path).unwrap();
        assert!(
            text.starts_with("#!/usr/bin/env python3"),
            "only Python fakes run on Windows: {}",
            path.display()
        );
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let mut cmd = path.as_os_str().to_owned();
        cmd.push(".cmd");
        let body = match launcher {
            Launcher::Wrapper => format!("@{} \"%~dp0{name}\" %*\r\n", python_runner()),
            Launcher::PlainCmd => format!(
                "@echo off\r\nsetlocal\r\n{} \"%~dp0{name}\" %*\r\n",
                python_runner()
            ),
            Launcher::NpmShim => {
                let dir = path.parent().unwrap();
                std::fs::copy(path, dir.join(format!("{name}.js"))).unwrap();
                node_from_python(dir);
                npm_shim_text(&format!("{name}.js"))
            }
        };
        let cmd = PathBuf::from(cmd);
        std::fs::write(&cmd, body).unwrap();
        cmd
    }
}

/// The shim `npm install -g` writes (cmd-shim) for a package whose bin is `rel`.
pub fn npm_shim_text(rel: &str) -> String {
    format!(
        "@ECHO off\r\nGOTO start\r\n:find_dp0\r\nSET dp0=%~dp0\r\nEXIT /b\r\n:start\r\nSETLOCAL\r\nCALL :find_dp0\r\n\r\nIF EXIST \"%dp0%\\node.exe\" (\r\n  SET \"_prog=%dp0%\\node.exe\"\r\n) ELSE (\r\n  SET \"_prog=node\"\r\n  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n)\r\n\r\nendLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\{rel}\" %*\r\n"
    )
}

/// `"<py.exe>" -3`, else `"<python.exe>"`.
#[cfg(windows)]
fn python_runner() -> String {
    let found = |name: &str| {
        path_dirs()
            .into_iter()
            .map(|d| d.join(name))
            .find(|p| ok(p))
    };
    found("py.exe")
        .or_else(|| Some(PathBuf::from(r"C:\Windows\py.exe")).filter(|p| p.is_file()))
        .map(|py| format!("\"{}\" -3", py.display()))
        .or_else(|| found("python.exe").map(|p| format!("\"{}\"", p.display())))
        .expect("Python 3 (py.exe or python.exe) is needed for the fake CLIs on Windows")
}

#[cfg(windows)]
fn path_dirs() -> Vec<PathBuf> {
    std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).collect())
        .unwrap_or_default()
}

/// A real file, not the Microsoft Store alias.
#[cfg(windows)]
fn ok(p: &Path) -> bool {
    p.is_file() && !p.to_string_lossy().contains("WindowsApps")
}

/// Puts a `node.exe` in `dir` that is Python: `python.exe` and its DLLs copied, the standard
/// library found through `node._pth`.
#[cfg(windows)]
fn node_from_python(dir: &Path) {
    let out = std::process::Command::new(python_program())
        .args(["-c", "import sys; print(sys.base_prefix)"])
        .output()
        .unwrap();
    let home = PathBuf::from(String::from_utf8_lossy(&out.stdout).trim());
    assert!(home.join("python.exe").is_file(), "{}", home.display());
    std::fs::copy(home.join("python.exe"), dir.join("node.exe")).unwrap();
    for e in std::fs::read_dir(&home).unwrap().flatten() {
        let n = e.file_name().to_string_lossy().to_ascii_lowercase();
        if n.ends_with(".dll") {
            std::fs::copy(e.path(), dir.join(e.file_name())).unwrap();
        }
    }
    let pth = format!(
        "{}\r\n{}\r\n",
        home.join("Lib").display(),
        home.join("DLLs").display()
    );
    std::fs::write(dir.join("node._pth"), pth).unwrap();
}

#[cfg(windows)]
fn python_program() -> PathBuf {
    path_dirs()
        .into_iter()
        .map(|d| d.join("python.exe"))
        .find(|p| ok(p))
        .or_else(|| Some(PathBuf::from(r"C:\Windows\py.exe")).filter(|p| p.is_file()))
        .expect("Python 3 is needed for the fake CLIs on Windows")
}
