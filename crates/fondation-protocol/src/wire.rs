//! Binary wire codec (named msgpack, zstd above a threshold).

use thiserror::Error;

use crate::WireFrame;

const ZSTD_THRESHOLD_BYTES: usize = 512;
pub(crate) const FLAG_ZSTD: u8 = 0x01;

#[derive(Debug, Error)]
pub enum WireError {
    #[error("empty wire frame")]
    EmptyFrame,
    #[error("unsupported wire flags: {0:#x}")]
    UnsupportedFlags(u8),
    #[error("msgpack encode error: {0}")]
    Encode(#[from] rmp_serde::encode::Error),
    #[error("msgpack decode error: {0}")]
    Decode(#[from] rmp_serde::decode::Error),
    #[error("zstd compression error: {0}")]
    Zstd(#[from] std::io::Error),
}

impl WireFrame {
    pub fn encode(&self) -> Result<Vec<u8>, WireError> {
        let raw = rmp_serde::to_vec_named(self)?;
        if raw.len() > ZSTD_THRESHOLD_BYTES {
            let compressed = zstd::bulk::compress(&raw, 1)?;
            let mut out = Vec::with_capacity(1 + compressed.len());
            out.push(FLAG_ZSTD);
            out.extend_from_slice(&compressed);
            Ok(out)
        } else {
            let mut out = Vec::with_capacity(1 + raw.len());
            out.push(0x00);
            out.extend_from_slice(&raw);
            Ok(out)
        }
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, WireError> {
        let (&flags, body) = bytes.split_first().ok_or(WireError::EmptyFrame)?;
        match flags {
            0x00 => Ok(rmp_serde::from_slice(body)?),
            FLAG_ZSTD => {
                let raw = zstd::bulk::decompress(body, 16 * 1024 * 1024)?;
                Ok(rmp_serde::from_slice(&raw)?)
            }
            other => Err(WireError::UnsupportedFlags(other)),
        }
    }
}
