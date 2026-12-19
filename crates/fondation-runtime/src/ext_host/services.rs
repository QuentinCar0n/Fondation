//! Typed host services extensions find through the host's [`Slots`] (plan task 5.2).
//!
//! - [`ConnectInfo`]: the Connect machine name and device list age, registered by
//!   `fondation-remote` (`cloud_relay::register_connect_info`). Absent means this Mac is not
//!   linked to Connect, and an extension behaves as it does without Connect.
//! - Presence: proof of presence of this data directory ([`crate::server::presence::shared`]).

use std::sync::Arc;

use fondation_ext_api::{HostHandle, Slots};

use crate::server::presence::{self, Presence};

pub trait ConnectInfo: Send + Sync {
    fn machine_name(&self) -> String;
    fn device_list_age_ms(&self, now_ms: i64) -> Option<i64>;
}

/// `Slots` holds sized types: the trait object rides in this wrapper.
struct ConnectSlot(Arc<dyn ConnectInfo>);

/// Registers the Connect service. A second call keeps the first one.
pub fn set_connect_info(slots: &Slots, info: Arc<dyn ConnectInfo>) {
    let _ = slots.set(Arc::new(ConnectSlot(info)));
}

/// The services of [`HostHandle`] that need runtime types.
pub trait HostServicesExt {
    fn connect_info(&self) -> Option<Arc<dyn ConnectInfo>>;
    fn presence(&self) -> Arc<Presence>;
}

impl HostServicesExt for HostHandle {
    fn connect_info(&self) -> Option<Arc<dyn ConnectInfo>> {
        self.services()
            .get::<ConnectSlot>()
            .map(|s| Arc::clone(&s.0))
    }

    fn presence(&self) -> Arc<Presence> {
        presence::shared(&self.host_data_dir())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::StoreHost;
    use fondation_store::FondationStore;

    fn handle(dir: &std::path::Path) -> (HostHandle, Arc<StoreHost>) {
        let store = Arc::new(FondationStore::open(dir).unwrap());
        let host = Arc::new(StoreHost::new(store));
        (HostHandle::new("dev.x", host.clone()), host)
    }

    struct Linked;
    impl ConnectInfo for Linked {
        fn machine_name(&self) -> String {
            "Studio".into()
        }
        fn device_list_age_ms(&self, _now_ms: i64) -> Option<i64> {
            Some(5)
        }
    }

    #[test]
    fn connect_info_absent_means_not_linked() {
        let dir = tempfile::tempdir().unwrap();
        let (h, host) = handle(dir.path());
        assert!(h.connect_info().is_none());
        use fondation_ext_api::HostServices;
        set_connect_info(host.slots(), Arc::new(Linked));
        let info = h.connect_info().expect("registered");
        assert_eq!(info.machine_name(), "Studio");
        assert_eq!(info.device_list_age_ms(0), Some(5));
    }

    #[test]
    fn presence_shared_per_data_dir() {
        let dir = tempfile::tempdir().unwrap();
        let (h, _) = handle(dir.path());
        assert!(Arc::ptr_eq(&h.presence(), &h.presence()));
    }
}
