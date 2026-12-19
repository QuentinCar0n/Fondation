//! Binary wire codec (named msgpack, zstd above a threshold) and protocol negotiation.

use thiserror::Error;

use crate::{PROTOCOL_VERSION, WireFrame};

/// Oldest client protocol a `Hello` may carry. Raise it only with a change that drops support
/// for the older shape; a client below it gets `protocol_too_old`.
pub const MIN_PROTOCOL_VERSION: u16 = 1;

/// Outcome of a `Hello`: the version both sides speak, or the error frame to send back.
pub fn negotiate_protocol(client: u16) -> Result<u16, (&'static str, String)> {
    if client < MIN_PROTOCOL_VERSION {
        return Err((
            "protocol_too_old",
            format!(
                "This app speaks protocol {client}; the Mac accepts {MIN_PROTOCOL_VERSION} to {PROTOCOL_VERSION}. Update the app."
            ),
        ));
    }
    if client > PROTOCOL_VERSION {
        return Err((
            "protocol_too_new",
            format!(
                "This app speaks protocol {client}; the Mac accepts {MIN_PROTOCOL_VERSION} to {PROTOCOL_VERSION}. Update Fondation on the Mac."
            ),
        ));
    }
    Ok(client)
}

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
