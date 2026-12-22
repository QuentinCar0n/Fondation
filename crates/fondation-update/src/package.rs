//! The Windows release archive, `fondationd-x86_64-pc-windows-msvc.zip`: `fondationd.exe` and
//! `fondationd-launcher.exe` at its root (plus LICENSE, NOTICE and README.md, ignored here).
//!
//! Opened only after the signature and the SHA-256 of its bytes were verified
//! ([`crate::verify_artifact`]). Only the two programs are read, by their exact names at the
//! root of the archive, each with a size limit; nothing is ever extracted by path.

use std::io::Read;

use fondation_platform::exe_swap::PROGRAMS;

/// Largest program the archive may hold (a release `fondationd.exe` is well under it).
pub const MAX_ENTRY: u64 = 512 << 20;

/// The two programs of a Windows release.
#[derive(Debug)]
pub struct Package {
    pub daemon: Vec<u8>,
    pub launcher: Vec<u8>,
}

/// Reads `fondationd.exe` and `fondationd-launcher.exe` from the verified archive bytes.
pub fn read_package(zip: &[u8]) -> Result<Package, String> {
    read_with_limit(zip, MAX_ENTRY)
}

fn read_with_limit(zip: &[u8], limit: u64) -> Result<Package, String> {
    let unreadable = |e: &dyn std::fmt::Display| format!("The update archive cannot be read: {e}");
    let mut archive =
        zip::ZipArchive::new(std::io::Cursor::new(zip)).map_err(|e| unreadable(&e))?;
    // The reader keeps one entry per name: a name written twice is refused, not resolved.
    if archive.has_duplicate_names() {
        return Err("The update archive holds the same name twice.".into());
    }
    let mut found: [Option<Vec<u8>>; 2] = [None, None];
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).map_err(|e| unreadable(&e))?;
        // The exact name at the root, byte for byte: no path, no case folding.
        let Some(slot) = PROGRAMS
            .iter()
            .position(|p| entry.name_raw() == p.as_bytes())
        else {
            continue;
        };
        let name = PROGRAMS[slot];
        if found[slot].is_some() {
            return Err(format!("The update archive holds {name} twice."));
        }
        if !entry.is_file() || entry.size() > limit {
            return Err(format!(
                "The update archive's {name} is too large or not a file."
            ));
        }
        // The guard that holds: the declared size is checked against the limit above, and the
        // zip reader refuses to inflate past the declared size ("larger than its declared
        // uncompressed size"), so never more than the limit is inflated.
        let mut bytes = Vec::new();
        entry.read_to_end(&mut bytes).map_err(|e| unreadable(&e))?;
        found[slot] = Some(bytes);
    }
    let [daemon, launcher] = found;
    let missing = |name: &str| format!("The update archive has no {name}.");
    Ok(Package {
        daemon: daemon.ok_or_else(|| missing(PROGRAMS[0]))?,
        launcher: launcher.ok_or_else(|| missing(PROGRAMS[1]))?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::path::Path;

    /// A zip of `entries` written by the `zip` crate (deflate, as `tar.exe -a` makes it).
    fn deflated(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut w = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        let opts = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated);
        for (name, bytes) in entries {
            w.start_file(*name, opts).unwrap();
            w.write_all(bytes).unwrap();
        }
        w.finish().unwrap().into_inner()
    }

    /// A stored zip written by hand, so it can hold what the `zip` writer refuses (the same
    /// name twice).
    fn stored(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut central = Vec::new();
        for (name, bytes) in entries {
            let offset = out.len() as u32;
            let crc = crc32fast::hash(bytes);
            let len = bytes.len() as u32;
            let n = name.len() as u16;
            let fields = |v: &mut Vec<u8>| {
                v.extend_from_slice(&20u16.to_le_bytes()); // version needed
                v.extend_from_slice(&0u16.to_le_bytes()); // flags
                v.extend_from_slice(&0u16.to_le_bytes()); // stored
                v.extend_from_slice(&0u32.to_le_bytes()); // time, date
                v.extend_from_slice(&crc.to_le_bytes());
                v.extend_from_slice(&len.to_le_bytes());
                v.extend_from_slice(&len.to_le_bytes());
                v.extend_from_slice(&n.to_le_bytes());
                v.extend_from_slice(&0u16.to_le_bytes()); // extra
            };
            out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
            fields(&mut out);
            out.extend_from_slice(name.as_bytes());
            out.extend_from_slice(bytes);
            central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes()); // version made by
            fields(&mut central);
            central.extend_from_slice(&[0; 6]); // comment, disk, internal attributes
            central.extend_from_slice(&0u32.to_le_bytes()); // external attributes
            central.extend_from_slice(&offset.to_le_bytes());
            central.extend_from_slice(name.as_bytes());
        }
        let cd_offset = out.len() as u32;
        let count = entries.len() as u16;
        out.extend_from_slice(&central);
        out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        out.extend_from_slice(&[0; 4]); // disk numbers
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&(central.len() as u32).to_le_bytes());
        out.extend_from_slice(&cd_offset.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    /// The release zip is made by Windows' own `tar.exe -a` (`build-daemon.sh windows`): the
    /// reader takes its entries, compressed, at their exact names.
    #[test]
    fn a_zip_made_by_windows_tar_is_read() {
        let tar = Path::new(r"C:\Windows\System32\tar.exe");
        if !tar.is_file() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let stage = dir.path().join("stage");
        std::fs::create_dir(&stage).unwrap();
        let daemon: Vec<u8> = (0..200_000u32)
            .flat_map(|i| (i % 251).to_le_bytes())
            .collect();
        std::fs::write(stage.join("fondationd.exe"), &daemon).unwrap();
        std::fs::write(stage.join("fondationd-launcher.exe"), b"launcher").unwrap();
        std::fs::write(stage.join("README.md"), b"readme").unwrap();
        let zip = dir.path().join("out.zip");
        let status = std::process::Command::new(tar)
            .current_dir(&stage)
            .args(["-a", "-c", "-f"])
            .arg(&zip)
            .args(["fondationd.exe", "fondationd-launcher.exe", "README.md"])
            .status()
            .unwrap();
        assert!(status.success());
        let bytes = std::fs::read(&zip).unwrap();
        assert!(bytes.len() < daemon.len(), "tar -a compresses");
        let p = read_package(&bytes).unwrap();
        assert_eq!(p.daemon, daemon);
        assert_eq!(p.launcher, b"launcher");
    }

    #[test]
    fn zip_artifact_extracts_exe() {
        let zip = deflated(&[
            ("fondationd.exe", b"daemon bytes"),
            ("fondationd-launcher.exe", b"launcher bytes"),
            ("LICENSE", b"license"),
            ("NOTICE", b"notice"),
            ("README.md", b"readme"),
        ]);
        let p = read_package(&zip).unwrap();
        assert_eq!(p.daemon, b"daemon bytes");
        assert_eq!(p.launcher, b"launcher bytes");
        // The hand-made stored form reads the same.
        let p = read_package(&stored(&[
            ("fondationd-launcher.exe", b"l"),
            ("fondationd.exe", b"d"),
        ]))
        .unwrap();
        assert_eq!(
            (p.daemon.as_slice(), p.launcher.as_slice()),
            (&b"d"[..], &b"l"[..])
        );
    }

    #[test]
    fn an_entry_missing_is_refused() {
        let err = read_package(&deflated(&[("fondationd.exe", b"d")])).unwrap_err();
        assert!(err.contains("fondationd-launcher.exe"), "{err}");
        let err = read_package(&deflated(&[("fondationd-launcher.exe", b"l")])).unwrap_err();
        assert!(err.contains("fondationd.exe"), "{err}");
        assert!(read_package(b"not a zip").is_err());
    }

    #[test]
    fn an_entry_twice_is_refused() {
        let zip = stored(&[
            ("fondationd.exe", b"one"),
            ("fondationd-launcher.exe", b"l"),
            ("fondationd.exe", b"two"),
        ]);
        let err = read_package(&zip).unwrap_err();
        assert!(err.contains("twice"), "{err}");
    }

    #[test]
    fn entries_out_of_the_root_are_never_taken() {
        for name in [
            "..\\fondationd.exe",
            "../fondationd.exe",
            "bin/fondationd.exe",
            "./fondationd.exe",
            "FONDATIOND.EXE",
        ] {
            let zip = stored(&[(name, b"evil"), ("fondationd-launcher.exe", b"l")]);
            let err = read_package(&zip).unwrap_err();
            assert!(err.contains("no fondationd.exe"), "{name}: {err}");
            // Next to the real one it is ignored.
            let zip = stored(&[
                (name, b"evil"),
                ("fondationd.exe", b"d"),
                ("fondationd-launcher.exe", b"l"),
            ]);
            assert_eq!(read_package(&zip).unwrap().daemon, b"d", "{name}");
        }
    }

    #[test]
    fn an_entry_over_the_size_limit_is_refused() {
        let big = vec![0u8; 4096];
        let zip = deflated(&[("fondationd.exe", &big), ("fondationd-launcher.exe", b"l")]);
        let err = read_with_limit(&zip, 1024).unwrap_err();
        assert!(err.contains("too large"), "{err}");
        assert!(read_with_limit(&zip, 4096).is_ok());
    }

    /// A deflated entry whose declared size is a lie (16 bytes for 64 KiB of zeros, a zip bomb
    /// in small) passes the declared-size check, and the zip reader stops it at the declared
    /// size: its own guard is the one that holds.
    #[test]
    fn a_declared_size_smaller_than_the_data_is_refused() {
        let zeros = vec![0u8; 64 << 10];
        let mut lying = deflated(&[
            ("fondationd.exe", &zeros),
            ("fondationd-launcher.exe", b"l"),
        ]);
        patch_uncompressed_size(&mut lying, "fondationd.exe", 16);
        let err = read_with_limit(&lying, 1024).unwrap_err();
        assert!(err.contains("larger than its declared"), "{err}");
    }

    /// Rewrites the uncompressed size only of `name`, in its local and central headers.
    fn patch_uncompressed_size(zip: &mut [u8], name: &str, size: u32) {
        for sig in [0x0403_4b50u32, 0x0201_4b50] {
            let sig = sig.to_le_bytes();
            let mut i = 0;
            while i + 4 <= zip.len() {
                if zip[i..i + 4] == sig {
                    // Local: uncompressed size at 22, name at 30. Central: at 24, name at 46.
                    let (at, name_at) = if sig[2] == 0x03 { (22, 30) } else { (24, 46) };
                    if zip.get(i + name_at..i + name_at + name.len()) == Some(name.as_bytes()) {
                        zip[i + at..i + at + 4].copy_from_slice(&size.to_le_bytes());
                    }
                }
                i += 1;
            }
        }
    }
}
