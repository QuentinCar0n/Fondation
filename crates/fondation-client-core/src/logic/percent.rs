//! Percent encoding as Foundation does it.

/// `addingPercentEncoding` with ASCII letters, digits and `extra` allowed.
pub(crate) fn encode(s: &str, extra: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || extra.as_bytes().contains(&b) {
            out.push(char::from(b));
        } else {
            out.push('%');
            for digit in [b >> 4, b & 0xF] {
                out.push(char::from(b"0123456789ABCDEF"[usize::from(digit)]));
            }
        }
    }
    out
}

/// `removingPercentEncoding`: none when an escape is broken or the bytes are not UTF-8.
pub(crate) fn decode(s: &str) -> Option<String> {
    if !s.contains('%') {
        return Some(s.to_string());
    }
    let mut out = Vec::with_capacity(s.len());
    let mut bytes = s.bytes();
    while let Some(b) = bytes.next() {
        if b == b'%' {
            let mut digit = || char::from(bytes.next()?).to_digit(16);
            let (high, low) = (digit()?, digit()?);
            out.push((high * 16 + low) as u8);
        } else {
            out.push(b);
        }
    }
    String::from_utf8(out).ok()
}

/// `removingPercentEncoding ?? s`.
pub(crate) fn decode_or_raw(s: &str) -> String {
    decode(s).unwrap_or_else(|| s.to_string())
}

/// Value of the first query item called `name` of a URL (`URLComponents.queryItems`): a `+` stays a
/// plus.
pub(crate) fn query_value(url: &str, name: &str) -> Option<String> {
    let url = url.split('#').next().unwrap_or(url);
    let (_, query) = url.split_once('?')?;
    let item = query.split('&').find(|item| {
        let key = item.split_once('=').map_or(*item, |(k, _)| k);
        decode_or_raw(key) == name
    })?;
    item.split_once('=').map(|(_, v)| decode_or_raw(v))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_and_broken_escapes() {
        assert_eq!(encode("a b+é", "-._~"), "a%20b%2B%C3%A9");
        assert_eq!(decode("a%20b%2B%C3%A9").as_deref(), Some("a b+é"));
        assert_eq!(decode("50%"), None);
        assert_eq!(decode("%zz"), None);
        assert_eq!(decode("%FF"), None);
    }

    #[test]
    fn query_values_are_decoded_once() {
        let url = "x://v1/a?text=1%2B1&start=+2&empty";
        assert_eq!(query_value(url, "text").as_deref(), Some("1+1"));
        assert_eq!(query_value(url, "start").as_deref(), Some("+2"));
        assert_eq!(query_value(url, "empty"), None);
    }
}
