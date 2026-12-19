//! A type-keyed, set-once map of shared services (for example the bots runtime).
//!
//! The assembly sets each service once at boot; the core and extensions read it by type
//! without the core naming the type's crate.

use std::any::{Any, TypeId};
use std::collections::HashMap;
use std::sync::Arc;

use parking_lot::RwLock;

#[derive(Default)]
pub struct Slots {
    map: RwLock<HashMap<TypeId, Arc<dyn Any + Send + Sync>>>,
}

impl Slots {
    /// Sets the service of type `T`. A second set is refused and hands the value back.
    pub fn set<T: Any + Send + Sync>(&self, v: Arc<T>) -> Result<(), Arc<T>> {
        let mut map = self.map.write();
        if map.contains_key(&TypeId::of::<T>()) {
            return Err(v);
        }
        map.insert(TypeId::of::<T>(), v);
        Ok(())
    }

    /// The service of type `T`, when one was set.
    pub fn get<T: Any + Send + Sync>(&self) -> Option<Arc<T>> {
        let map = self.map.read();
        let v = map.get(&TypeId::of::<T>())?.clone();
        v.downcast::<T>().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Debug, PartialEq)]
    struct Svc(u32);

    #[test]
    fn slot_is_set_once() {
        let s = Slots::default();
        assert!(s.get::<Svc>().is_none());
        assert!(s.set(Arc::new(Svc(1))).is_ok());
        let again = s.set(Arc::new(Svc(2)));
        assert_eq!(*again.unwrap_err(), Svc(2));
        assert_eq!(*s.get::<Svc>().unwrap(), Svc(1));
    }
}
