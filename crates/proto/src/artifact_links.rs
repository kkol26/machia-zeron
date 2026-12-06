//! Parse artifact links in messages at both the client and host boundary.

use pulldown_cmark::{Event, Parser, Tag, TagEnd};

pub fn links(body: &str) -> Vec<(String, String)> {
    let mut open = Vec::new();
    let mut links = Vec::new();
    for event in Parser::new(body) {
        match event {
            Event::Start(Tag::Link { dest_url, .. } | Tag::Image { dest_url, .. }) => {
                open.push((dest_url.into_string(), String::new()));
            }
            Event::Text(text) | Event::Code(text) => {
                for (_, label) in &mut open {
                    label.push_str(&text);
                }
            }
            Event::End(TagEnd::Link | TagEnd::Image) => {
                if let Some(link) = open.pop() {
                    links.push(link);
                }
            }
            _ => {}
        }
    }
    links
}

/// Normalize the path disclosed by a reply. Schemes other than the app's
/// local sandbox syntax and explicit local file URLs are never file reads.
pub fn file_path(url: &str) -> Option<String> {
    let path = if let Some(path) = url.strip_prefix("sandbox:") {
        path
    } else if let Some(path) = url.strip_prefix("file://") {
        if !path.starts_with('/') {
            return None;
        }
        let windows_drive = path.as_bytes().get(2) == Some(&b':');
        if windows_drive { &path[1..] } else { path }
    } else {
        url
    };
    let path = decode_path(path);
    (!path.is_empty() && !path.contains("://") && !path.contains('\0')).then_some(path)
}

fn decode_path(path: &str) -> String {
    let mut decoded = Vec::with_capacity(path.len());
    let mut bytes = path.as_bytes().iter().copied();
    while let Some(byte) = bytes.next() {
        if byte == b'%' {
            let pair = [bytes.next(), bytes.next()];
            let digit = |byte: Option<u8>| {
                byte.and_then(|byte| (byte as char).to_digit(16))
                    .map(|n| n as u8)
            };
            match (digit(pair[0]), digit(pair[1])) {
                (Some(a), Some(b)) => decoded.push(a * 16 + b),
                _ => return path.to_owned(),
            }
        } else {
            decoded.push(byte);
        }
    }
    String::from_utf8(decoded).unwrap_or_else(|_| path.to_owned())
}
