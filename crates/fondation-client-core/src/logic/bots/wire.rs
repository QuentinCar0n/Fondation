//! Lenient reads of the JSON of the bots: a field of another type than expected is absent, an
//! element that cannot be read is skipped.

use serde_json::{Map, Value};

use crate::logic::swift::{as_int, json_object};

/// An object, read field by field.
#[derive(Clone, Copy)]
pub(super) struct Obj<'a>(pub &'a Map<String, Value>);

impl<'a> Obj<'a> {
    pub fn of(v: &'a Value) -> Option<Self> {
        v.as_object().map(Obj)
    }

    pub fn get(self, key: &str) -> Option<&'a Value> {
        self.0.get(key).filter(|v| !v.is_null())
    }

    pub fn str(self, key: &str) -> Option<String> {
        self.get(key)?.as_str().map(Into::into)
    }

    pub fn text(self, key: &str) -> String {
        self.str(key).unwrap_or_default()
    }

    pub fn int(self, key: &str) -> Option<i64> {
        self.get(key).filter(|v| v.is_number()).and_then(as_int)
    }

    pub fn number(self, key: &str) -> Option<f64> {
        self.get(key)?.as_f64()
    }

    pub fn bool(self, key: &str) -> Option<bool> {
        self.get(key)?.as_bool()
    }

    pub fn obj(self, key: &str) -> Option<Obj<'a>> {
        Obj::of(self.get(key)?)
    }

    /// A list of texts; none when one of them is not.
    pub fn strings(self, key: &str) -> Option<Vec<String>> {
        let list = self.get(key)?.as_array()?;
        list.iter().map(|v| v.as_str().map(Into::into)).collect()
    }

    /// The elements `read` understands.
    pub fn list<T>(self, key: &str, read: impl Fn(Obj<'a>) -> Option<T>) -> Vec<T> {
        let list = self.get(key).and_then(Value::as_array);
        list.into_iter()
            .flatten()
            .filter_map(|v| read(Obj::of(v)?))
            .collect()
    }
}

/// Runs `read` on the object of a JSON text.
pub(super) fn object<T>(json: &str, read: impl FnOnce(Obj) -> Option<T>) -> Option<T> {
    read(Obj(&json_object(json)?))
}

/// The elements of a JSON list that `read` understands; none when it is not a list.
pub(super) fn list<T>(json: &str, read: impl Fn(Obj) -> Option<T>) -> Option<Vec<T>> {
    let v: Value = serde_json::from_str(json).ok()?;
    let items = v.as_array()?.iter();
    Some(items.filter_map(|v| read(Obj::of(v)?)).collect())
}

/// `screen_busy` as "Screen busy".
pub(super) fn wire_label(raw: &str) -> String {
    capitalized(&raw.replace('_', " "))
}

/// The first character in upper case.
pub(super) fn capitalized(s: &str) -> String {
    let first = crate::logic::swift_text::prefix(s, 1);
    format!("{}{}", first.to_uppercase(), &s[first.len()..])
}

/// An enum of the wire: known names, and `Unknown` with the text of a newer machine.
macro_rules! wire_enum {
    ($(#[$doc:meta])* $name:ident { $($variant:ident = $wire:literal),+ $(,)? }) => {
        $(#[$doc])*
        #[derive(Debug, Clone, PartialEq, Eq, Hash, uniffi::Enum)]
        pub enum $name {
            $($variant,)+
            /// A value of a newer machine.
            Unknown { raw: String },
        }

        #[allow(dead_code)]
        impl $name {
            pub(crate) fn from_wire(raw: &str) -> Self {
                match raw {
                    $($wire => Self::$variant,)+
                    _ => Self::Unknown { raw: raw.into() },
                }
            }

            pub(crate) fn wire(&self) -> &str {
                match self {
                    $(Self::$variant => $wire,)+
                    Self::Unknown { raw } => raw,
                }
            }
        }
    };
}
pub(super) use wire_enum;
