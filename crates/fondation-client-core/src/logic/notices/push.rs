//! When the push token of this install is sent to the account service (`PushRegistration.swift`).
//! `FondationClient::register_push_token` makes the call.

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::logic::state::{DeviceState, StateError};

const KEY: &str = "fondation.pushRegistration";
/// Sent again after this: the service may have dropped it.
const REFRESH_MS: i64 = 24 * 3600 * 1000;

/// A push token as the service knows it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct PushTarget {
    /// FCM registration token, WNS channel, or APNs token in lowercase hexadecimal.
    pub token: String,
    /// Device id in the account.
    pub device_id: String,
    /// APNs only: the development gateway.
    pub sandbox: bool,
    /// URL of the account service.
    pub service: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Saved {
    #[serde(flatten)]
    target: PushTarget,
    at_ms: i64,
}

/// The next call to the service.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PushStep {
    Nothing,
    /// Register the token, then `push_registered`.
    Register {
        target: PushTarget,
    },
    /// Notifications were turned off: `DELETE v1/devices/push-token`, then `push_forgotten`.
    Unregister,
    /// Signed out: the service dropped the token with the session. `push_forgotten`, no call.
    Forget,
}

/// `token`: what the system gave this launch, if anything. `device_id`: while signed in and
/// approved. `enabled`: notifications allowed, and "Device Notifications" on.
#[uniffi::export]
pub fn push_step(
    state: &DeviceState,
    token: Option<String>,
    device_id: Option<String>,
    sandbox: bool,
    service: String,
    enabled: bool,
    now_ms: i64,
) -> PushStep {
    let last: Option<Saved> = state.pref(KEY).and_then(|v| serde_json::from_value(v).ok());
    let set = |v: Option<String>| v.filter(|s| !s.is_empty());
    let Some(device_id) = set(device_id) else {
        return last.map_or(PushStep::Nothing, |_| PushStep::Forget);
    };
    if !enabled {
        return last.map_or(PushStep::Nothing, |_| PushStep::Unregister);
    }
    let Some(token) = set(token) else {
        return PushStep::Nothing;
    };
    let target = PushTarget {
        token,
        device_id,
        sandbox,
        service,
    };
    match last {
        Some(l) if l.target == target && now_ms - l.at_ms < REFRESH_MS => PushStep::Nothing,
        _ => PushStep::Register { target },
    }
}

/// The service took the token.
#[uniffi::export]
pub fn push_registered(
    state: &DeviceState,
    target: PushTarget,
    now_ms: i64,
) -> Result<(), StateError> {
    let saved = Saved {
        target,
        at_ms: now_ms,
    };
    state.set_pref(KEY, json!(saved))
}

#[uniffi::export]
pub fn push_forgotten(state: &DeviceState) -> Result<(), StateError> {
    state.remove_pref(KEY)
}

#[cfg(test)]
mod tests {
    use super::*;

    const T0: i64 = 1_800_000_000_000;

    fn target(token: &str, device: &str) -> PushTarget {
        PushTarget {
            token: token.into(),
            device_id: device.into(),
            sandbox: true,
            service: "https://account.example".into(),
        }
    }
    fn step(
        d: &DeviceState,
        token: Option<&str>,
        device: Option<&str>,
        enabled: bool,
        now: i64,
    ) -> PushStep {
        let s = |v: Option<&str>| v.map(String::from);
        push_step(
            d,
            s(token),
            s(device),
            true,
            "https://account.example".into(),
            enabled,
            now,
        )
    }
    fn registered() -> std::sync::Arc<DeviceState> {
        let d = DeviceState::in_memory();
        push_registered(&d, target("ab01", "dev_1"), T0).unwrap();
        d
    }

    #[test]
    fn first_token_registers() {
        let d = DeviceState::in_memory();
        let s = step(&d, Some("ab01"), Some("dev_1"), true, T0);
        assert_eq!(
            s,
            PushStep::Register {
                target: target("ab01", "dev_1")
            }
        );
        assert_eq!(step(&d, None, Some("dev_1"), true, T0), PushStep::Nothing);
    }

    #[test]
    fn same_token_is_not_sent_again_until_the_daily_refresh() {
        let d = registered();
        let go = |now| step(&d, Some("ab01"), Some("dev_1"), true, now);
        assert_eq!(go(T0 + 3_600_000), PushStep::Nothing);
        assert!(matches!(go(T0 + REFRESH_MS + 1), PushStep::Register { .. }));
    }

    #[test]
    fn rotation_another_device_or_gateway_registers_again() {
        let d = registered();
        for (token, device) in [("cd02", "dev_1"), ("ab01", "dev_2")] {
            let s = step(&d, Some(token), Some(device), true, T0);
            assert_eq!(
                s,
                PushStep::Register {
                    target: target(token, device)
                }
            );
        }
        let s = push_step(
            &d,
            Some("ab01".into()),
            Some("dev_1".into()),
            false,
            "https://account.example".into(),
            true,
            T0,
        );
        assert!(matches!(s, PushStep::Register { .. }));
    }

    #[test]
    fn turning_notifications_off_unregisters() {
        let d = registered();
        assert_eq!(
            step(&d, Some("ab01"), Some("dev_1"), false, T0),
            PushStep::Unregister
        );
        push_forgotten(&d).unwrap();
        assert_eq!(
            step(&d, Some("ab01"), Some("dev_1"), false, T0),
            PushStep::Nothing
        );
    }

    #[test]
    fn sign_out_forgets_without_a_call() {
        assert_eq!(
            step(&registered(), Some("ab01"), None, true, T0),
            PushStep::Forget
        );
        assert_eq!(
            step(&DeviceState::in_memory(), Some("ab01"), None, true, T0),
            PushStep::Nothing
        );
    }
}
