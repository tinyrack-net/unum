//! Bounded representation expressions. Only the caller resolves field references.
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use serde_json::Value;

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Error<E> {
    Malformed,
    TooLarge,
    Lookup(E),
}

pub(crate) struct Evaluator<F> {
    lookup: F,
    remaining: usize,
}
impl<E, F: FnMut(&str, &str) -> Result<String, E>> Evaluator<F> {
    pub(crate) fn new(lookup: F) -> Self {
        Self { lookup, remaining: 8 * 1024 * 1024 }
    }
    pub(crate) fn eval(&mut self, x: &Value) -> Result<String, Error<E>> {
        self.expr(x, 0)
    }
    fn expr(&mut self, x: &Value, depth: usize) -> Result<String, Error<E>> {
        if depth > 32 {
            return Err(Error::Malformed);
        }
        let out = match x {
            Value::String(s) => s.clone(),
            Value::Object(m) if m.len() == 2 && m.contains_key("ref") => (self.lookup)(
                x["ref"].as_str().ok_or(Error::Malformed)?,
                x["field"].as_str().ok_or(Error::Malformed)?,
            )
            .map_err(Error::Lookup)?,
            Value::Object(m) if m.len() == 1 => {
                let (op, arg) = m.iter().next().ok_or(Error::Malformed)?;
                match op.as_str() {
                    "concat" => {
                        let mut s = String::new();
                        for part in arg.as_array().ok_or(Error::Malformed)? {
                            s.push_str(&self.expr(part, depth + 1)?);
                        }
                        s
                    }
                    "base64" => STANDARD.encode(self.expr(arg, depth + 1)?),
                    "base64url" => URL_SAFE_NO_PAD.encode(self.expr(arg, depth + 1)?),
                    "encodeURIComponent" => encode(&self.expr(arg, depth + 1)?, false),
                    "form" => {
                        let mut s = String::new();
                        for (key, part) in arg.as_object().ok_or(Error::Malformed)? {
                            if !s.is_empty() {
                                s.push('&');
                            }
                            s.push_str(&encode(key, true));
                            s.push('=');
                            s.push_str(&encode(&self.expr(part, depth + 1)?, true));
                        }
                        s
                    }
                    "json" => self.tree(arg, depth + 1)?.to_string(),
                    _ => return Err(Error::Malformed),
                }
            }
            _ => return Err(Error::Malformed),
        };
        // Bound aggregate work, including repeated references and nested encodings.
        self.remaining = self.remaining.checked_sub(out.len() + 1).ok_or(Error::TooLarge)?;
        Ok(out)
    }
    fn object(&mut self, m: &serde_json::Map<String, Value>, depth: usize) -> Result<Value, Error<E>> {
        Ok(Value::Object(
            m.iter()
                .map(|(k, v)| Ok((k.clone(), self.tree(v, depth + 1)?)))
                .collect::<Result<_, Error<E>>>()?,
        ))
    }
    fn tree(&mut self, x: &Value, depth: usize) -> Result<Value, Error<E>> {
        if depth > 32 {
            return Err(Error::Malformed);
        }
        Ok(match x {
            // JS wraps literal objects whose keys would collide with expression tags.
            Value::Object(m) if m.len() == 1 && m.contains_key("object") => {
                self.object(x["object"].as_object().ok_or(Error::Malformed)?, depth)?
            }
            Value::Object(m)
                if (m.contains_key("ref") && m.contains_key("field"))
                    || (m.len() == 1
                        && m.keys().any(|k| {
                            matches!(
                                k.as_str(),
                                "concat" | "base64" | "base64url" | "encodeURIComponent" | "form" | "json"
                            )
                        })) =>
            {
                Value::String(self.expr(x, depth)?)
            }
            Value::Object(m) => self.object(m, depth)?,
            Value::Array(a) => {
                Value::Array(a.iter().map(|v| self.tree(v, depth + 1)).collect::<Result<_, _>>()?)
            }
            _ => x.clone(),
        })
    }
}

fn encode(s: &str, form: bool) -> String {
    const HEX: &[u8] = b"0123456789ABCDEF";
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"*-._".contains(&b) || (!form && b"!~'()".contains(&b)) {
            out.push(b as char);
        } else if form && b == b' ' {
            out.push('+');
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 15) as usize] as char);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn expression_encodings_and_literal_objects() {
        let mut e = Evaluator::new(|_, _| Ok::<_, ()>("a +/~é".into()));
        let r = json!({"ref":"a","field":"token"});
        assert_eq!(e.eval(&json!({"form":{"a b":r}})).unwrap(), "a+b=a+%2B%2F%7E%C3%A9");
        assert_eq!(e.eval(&json!({"encodeURIComponent":r})).unwrap(), "a%20%2B%2F~%C3%A9");
        assert_eq!(e.eval(&json!({"base64":"???>"})).unwrap(), "Pz8/Pg==");
        assert_eq!(e.eval(&json!({"base64url":"???>"})).unwrap(), "Pz8_Pg");
        let body = e
            .eval(&json!({"json":[null,1,true,{"object":r},{"concat":["x",r]},{"object":{"base64":r}}]}))
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&body).unwrap(),
            json!([null,1,true,r,"xa +/~é",{"base64":"a +/~é"}])
        );
        for bad in [
            json!({"ref":"a"}),
            json!({"concat":1}),
            json!({"ref":"a","field":"token","extra":0}),
            json!({"unknown":true}),
        ] {
            assert!(e.eval(&bad).is_err());
        }
    }

    #[test]
    fn lookup_failures_and_shared_budget() {
        let mut e = Evaluator::new(|_, _| Err(()));
        assert_eq!(e.eval(&json!({"ref":"a","field":"token"})), Err(Error::Lookup(())));
        e.remaining = 3;
        assert_eq!(e.eval(&json!("ab")).unwrap(), "ab");
        assert_eq!(e.eval(&json!("")), Err(Error::TooLarge));
        let nested = (0..33).fold(json!(""), |part, _| json!({"concat":[part]}));
        assert_eq!(e.eval(&nested), Err(Error::Malformed));
    }
}
