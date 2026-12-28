//! The page's types are written by hand (`health.service.ts`) and nothing else ties them
//! to the server. A field sent under another name is `undefined` there: a chart then draws
//! no line and says nothing. So this reads the types and holds the server's own JSON
//! against them, `null` told apart from a number, a number from its string.

use std::collections::BTreeSet;

use serde_json::Value;

const APP: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../frontend/src/app");

pub struct Page {
    src: String,
}

/// `s` split at each `sep` that lies in no bracket and no string.
fn split(s: &str, sep: char) -> Vec<&str> {
    let (mut depth, mut quoted, mut from, mut out) = (0i32, false, 0, Vec::new());
    for (i, c) in s.char_indices() {
        match c {
            '"' => quoted = !quoted,
            '{' | '[' | '(' | '<' if !quoted => depth += 1,
            '}' | ']' | ')' | '>' if !quoted => depth -= 1,
            _ if c == sep && depth == 0 && !quoted => {
                out.push(&s[from..i]);
                from = i + c.len_utf8();
            }
            _ => {}
        }
    }
    out.push(&s[from..]);
    out.into_iter()
        .map(str::trim)
        .filter(|x| !x.is_empty())
        .collect()
}

/// The source without its comments.
fn code(src: &str) -> String {
    let mut out = String::new();
    let mut rest = src;
    while let Some(i) = rest.find("/*") {
        out.push_str(&rest[..i]);
        rest = rest[i..].split_once("*/").map_or("", |(_, r)| r);
    }
    out.push_str(rest);
    out.lines()
        .map(|l| l.split_once("//").map_or(l, |(a, _)| a))
        .collect::<Vec<_>>()
        .join("\n")
}

/// An interface's or an object type's fields: name, whether it may be absent, type.
fn fields(body: &str) -> Vec<(&str, bool, &str)> {
    let inner = body.trim().trim_start_matches('{').trim_end_matches('}');
    split(inner, ';')
        .into_iter()
        .map(|f| {
            let (name, ty) = f.split_once(':').expect("a field has a type");
            let name = name.trim().trim_start_matches("readonly ");
            (name.trim_end_matches('?'), name.ends_with('?'), ty.trim())
        })
        .collect()
}

type Is = fn(&Value) -> bool;
/// The types that are said in one word.
const PLAIN: [(&str, Is); 4] = [
    ("number", Value::is_number),
    ("string", Value::is_string),
    ("boolean", Value::is_boolean),
    ("null", Value::is_null),
];

impl Page {
    pub fn read() -> Self {
        let file = |rel: &str| {
            std::fs::read_to_string(format!("{APP}/{rel}")).unwrap_or_else(|e| panic!("{rel}: {e}"))
        };
        Self {
            src: code(&file("services/health.service.ts")) + &code(&file("modes.ts")),
        }
    }

    /// What `ty` is short for: an interface's braces and fields, or a type's right side.
    fn named(&self, ty: &str) -> &str {
        let after = |head: String| self.src.split_once(&head).map(|(_, r)| r);
        if let Some(r) = after(format!("interface {ty} ")) {
            let end = r.find("\n}").expect("an interface ends");
            return &r[..end + 2];
        }
        let r = after(format!("type {ty} =")).unwrap_or_else(|| panic!("the page has no {ty}"));
        &r[..r.find(';').expect("a type ends")]
    }

    /// Where `v` is no `ty`, each place once.
    pub fn wrong(&self, ty: &str, v: &Value, at: &str, out: &mut BTreeSet<String>) {
        let ty = ty.trim();
        let any = split(ty, '|');
        if any.len() > 1 {
            // Of its alternatives the one that is nearest says what is wrong.
            let tried = any.iter().map(|t| {
                let mut w = BTreeSet::new();
                self.wrong(t, v, at, &mut w);
                w
            });
            let best = tried.min_by_key(BTreeSet::len).unwrap_or_default();
            if best.iter().any(|w| w.starts_with(&format!("{at} "))) {
                out.insert(format!("{at} is not {ty}: {}", kind(v)));
            } else {
                out.extend(best);
            }
            return;
        }
        let ok = if let Some((_, is)) = PLAIN.iter().find(|(name, _)| *name == ty) {
            is(v)
        } else if ty.starts_with('"') {
            v.as_str() == Some(ty.trim_matches('"'))
        } else if let Some(each) = ty.strip_suffix("[]") {
            for x in v.as_array().into_iter().flatten() {
                self.wrong(each, x, &format!("{at}[]"), out);
            }
            v.is_array()
        } else if let Some(kv) = ty.strip_prefix("Record<").and_then(|r| r.strip_suffix('>')) {
            for (_, x) in v.as_object().into_iter().flatten() {
                self.wrong(split(kv, ',')[1], x, &format!("{at}.*"), out);
            }
            v.is_object()
        } else if ty.starts_with('{') {
            for (name, optional, ty) in fields(ty) {
                match v.get(name) {
                    Some(x) => self.wrong(ty, x, &format!("{at}.{name}"), out),
                    None if optional => {}
                    None => _ = out.insert(format!("{at}.{name} is not sent")),
                }
            }
            v.is_object()
        } else {
            let body = match ty.split_once("[\"") {
                Some((of, field)) => {
                    let field = field.trim_end_matches("\"]");
                    let all = fields(self.named(of));
                    all.iter().find(|f| f.0 == field).expect("a field of it").2
                }
                None => self.named(ty),
            };
            return self.wrong(body, v, at, out);
        };
        if !ok {
            out.insert(format!("{at} is not {ty}: {}", kind(v)));
        }
    }
}

fn kind(v: &Value) -> &'static str {
    match v {
        Value::Null => "null",
        Value::Bool(_) => "a boolean",
        Value::Number(_) => "a number",
        Value::String(_) => "a string",
        Value::Array(_) => "an array",
        Value::Object(_) => "an object",
    }
}
