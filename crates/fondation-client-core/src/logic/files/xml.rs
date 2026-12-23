//! A walk through an XML text, as `XMLParser` of Foundation does it: no external entity, and what
//! was read before a mistake counts.

use quick_xml::Reader;
use quick_xml::escape::resolve_html5_entity;
use quick_xml::events::{BytesStart, Event};

pub(super) enum Xml<'a> {
    /// Name without its prefix, and the attributes as they are written.
    Start(&'a str, &'a Attributes),
    Text(&'a str),
    End(&'a str),
}

#[derive(Default)]
pub(super) struct Attributes(Vec<(String, String)>);

impl Attributes {
    pub fn get(&self, name: &str) -> Option<&str> {
        self.0.iter().find(|a| a.0 == name).map(|a| a.1.as_str())
    }

    /// `r:id`, or any attribute with another prefix for the same.
    pub fn relation(&self) -> Option<&str> {
        let any = || self.0.iter().find(|a| a.0.ends_with(":id"));
        self.get("r:id").or_else(|| any().map(|a| a.1.as_str()))
    }
}

fn attributes(e: &BytesStart) -> Attributes {
    let mut all = e.attributes();
    let read = all.with_checks(false).flatten().filter_map(|a| {
        let value = a
            .normalized_value(quick_xml::XmlVersion::Implicit1_0)
            .ok()?;
        Some((a.key.as_ref().to_string(), value.into_owned()))
    });
    Attributes(read.collect())
}

fn local(name: &str) -> &str {
    name.rsplit(':').next().unwrap_or(name)
}

pub(super) fn walk(bytes: &[u8], mut on: impl FnMut(Xml)) {
    let source = String::from_utf8_lossy(bytes);
    let mut reader = Reader::from_str(source.trim_start_matches('\u{FEFF}'));
    reader.config_mut().expand_empty_elements = true;
    while let Ok(event) = reader.read_event() {
        match event {
            Event::Start(e) => {
                let a = attributes(&e);
                on(Xml::Start(local(e.name().as_ref()), &a));
            }
            Event::End(e) => on(Xml::End(local(e.name().as_ref()))),
            Event::Text(t) => on(Xml::Text(&t.xml10_content())),
            Event::CData(t) => on(Xml::Text(&t.xml10_content())),
            // `&amp;` and `&#233;`, and the names of HTML that some books use.
            Event::GeneralRef(r) => match r.resolve_char_ref() {
                Ok(Some(c)) => on(Xml::Text(c.encode_utf8(&mut [0; 4]))),
                Ok(None) => on(Xml::Text(resolve_html5_entity(&r).unwrap_or(""))),
                Err(_) => return,
            },
            Event::Eof => return,
            _ => {}
        }
    }
}
