//! Fields of a JSON object read one by one, as `try? decodeIfPresent` does: a field of another
//! type is absent, and the rest is still read.

use serde_json::{Map, Value};

#[derive(Clone, Copy)]
pub(crate) struct Fields<'a>(pub &'a Map<String, Value>);

#[allow(dead_code)] // until the other areas use them
impl<'a> Fields<'a> {
    /// `None`: not an object.
    pub fn of(v: &'a Value) -> Option<Self> {
        v.as_object().map(Fields)
    }

    /// Present and not null.
    pub fn get(self, key: &str) -> Option<&'a Value> {
        self.0.get(key).filter(|v| !v.is_null())
    }

    pub fn text(self, key: &str) -> Option<String> {
        self.get(key)?.as_str().map(str::to_string)
    }

    /// A whole number; `2.0` is one.
    pub fn int(self, key: &str) -> Option<i64> {
        let v = self.get(key).filter(|v| v.is_number())?;
        super::swift::as_int(v)
    }

    pub fn number(self, key: &str) -> Option<f64> {
        self.get(key)?.as_f64()
    }

    pub fn flag(self, key: &str) -> Option<bool> {
        self.get(key)?.as_bool()
    }

    pub fn object(self, key: &str) -> Option<Fields<'a>> {
        self.get(key).and_then(Fields::of)
    }

    /// Every entry read by `read`; one it refuses makes the whole list absent.
    pub fn list<T>(self, key: &str, read: impl Fn(Fields<'a>) -> Option<T>) -> Option<Vec<T>> {
        let list = self.get(key)?.as_array()?;
        list.iter().map(|v| read(Fields::of(v)?)).collect()
    }

    pub fn texts(self, key: &str) -> Option<Vec<String>> {
        let list = self.get(key)?.as_array()?;
        list.iter()
            .map(|v| v.as_str().map(str::to_string))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_wrong_field_is_absent_alone() {
        let v = json!({"a": 1, "b": "x", "n": null, "f": 1.5, "l": [{"id": 1}, 2], "t": ["a"]});
        let f = Fields::of(&v).unwrap();
        assert_eq!(
            (f.int("a"), f.text("a"), f.flag("a")),
            (Some(1), None, None)
        );
        assert_eq!((f.int("f"), f.number("f")), (None, Some(1.5)));
        assert_eq!(f.text("b").as_deref(), Some("x"));
        assert!(f.get("n").is_none());
        assert_eq!(f.list("l", |f| f.int("id")), None);
        assert_eq!(f.texts("t"), Some(vec!["a".to_string()]));
    }
}
