//! The secret values this daemon handed to an agent or typed in a page since its start. An agent can
//! repeat one in a chat: the conversation backup hides them. In memory only.

use std::collections::BTreeSet;

use parking_lot::Mutex;

static GIVEN: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());

pub fn note_given(value: &str) {
    let mut given = GIVEN.lock();
    if !given.contains(value) {
        given.insert(value.to_string());
    }
}

pub fn given_values() -> Vec<String> {
    GIVEN.lock().iter().cloned().collect()
}
