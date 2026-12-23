//! DIAGNOSTICS: what a problem report holds and never holds. Crash and performance records, the
//! recent failures of the app, the zip the user shares, the opt-in upload, the support address, and
//! the traces of the machine (`Diagnostics*.swift`, `CrashDiagnostics.swift`, `FondationSupport`).

pub mod client_log;
pub mod export;
pub mod observability;
pub mod records;
pub mod redaction;
pub mod sharing;
pub mod support;
mod zip;
