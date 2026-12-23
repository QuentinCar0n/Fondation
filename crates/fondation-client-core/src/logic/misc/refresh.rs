//! When the providers and their models are read again (`refreshProviders`, `refreshModels`).

/// Waits before each try of `GET /api/providers`. A failure keeps the list shown; stop when the
/// app moves to another machine.
#[uniffi::export]
pub fn provider_retry_delays_ms() -> Vec<u32> {
    vec![0, 500, 1500]
}

/// Time the machine may take to ask every provider for its models
/// (`POST /api/providers/refresh`).
#[uniffi::export]
pub fn model_refresh_timeout_ms() -> u32 {
    90_000
}

/// Whether to ask the models again after a connection: at most every ten minutes, in the
/// background. A button asks at once.
#[uniffi::export]
pub fn should_refresh_models(last_ms: Option<i64>, now_ms: i64) -> bool {
    last_ms.is_none_or(|last| now_ms - last > 600_000)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn models_are_asked_every_ten_minutes_at_most() {
        assert!(should_refresh_models(None, 0));
        assert!(!should_refresh_models(Some(0), 600_000));
        assert!(should_refresh_models(Some(0), 600_001));
        assert_eq!(provider_retry_delays_ms().len(), 3);
    }
}
