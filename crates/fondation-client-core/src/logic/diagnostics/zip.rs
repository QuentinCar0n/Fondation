//! A zip of small text files. The archives of `logic::files` are only read.

use std::io::Write;

use flate2::write::DeflateEncoder;
use flate2::{Compression, Crc};

/// 1980-01-01: the entries have no date of their own.
const DATE: u16 = 0x21;

/// `None`: more than a plain zip holds (4 GiB, 65535 files).
pub(super) fn zip(files: &[(String, Vec<u8>)]) -> Option<Vec<u8>> {
    let (mut out, mut directory) = (vec![], vec![]);
    for (name, data) in files {
        let mut crc = Crc::new();
        crc.update(data);
        let mut deflate = DeflateEncoder::new(vec![], Compression::default());
        deflate.write_all(data).ok()?;
        let packed = deflate.finish().ok()?;
        let mut entry = vec![];
        for v in [20_u16, 1 << 11, 8, 0, DATE] {
            entry.extend(v.to_le_bytes());
        }
        entry.extend(crc.sum().to_le_bytes());
        entry.extend(u32::try_from(packed.len()).ok()?.to_le_bytes());
        entry.extend(u32::try_from(data.len()).ok()?.to_le_bytes());
        entry.extend(u16::try_from(name.len()).ok()?.to_le_bytes());
        entry.extend(0_u16.to_le_bytes());

        directory.extend(b"PK\x01\x02");
        directory.extend(20_u16.to_le_bytes());
        directory.extend(&entry);
        // Comment, disk, attributes.
        directory.extend([0; 10]);
        directory.extend(u32::try_from(out.len()).ok()?.to_le_bytes());
        directory.extend(name.as_bytes());

        out.extend(b"PK\x03\x04");
        out.extend(&entry);
        out.extend(name.as_bytes());
        out.extend(packed);
    }
    let count = u16::try_from(files.len()).ok()?;
    let start = u32::try_from(out.len()).ok()?;
    let size = u32::try_from(directory.len()).ok()?;
    out.extend(directory);
    out.extend(b"PK\x05\x06");
    out.extend([0; 4]);
    out.extend(count.to_le_bytes());
    out.extend(count.to_le_bytes());
    out.extend(size.to_le_bytes());
    out.extend(start.to_le_bytes());
    out.extend([0; 2]);
    Some(out)
}
