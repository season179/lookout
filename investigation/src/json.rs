//! A decision cannot safely use a question or answer whose ID occurs twice.
//! Check nested maps too, and never echo request or provider data in diagnostics.
use serde::de::{self, Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};
use std::fmt;

struct Unique(Value);

impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(de: D) -> Result<Self, D::Error> {
        de.deserialize_any(UniqueVisitor).map(Self)
    }
}

struct UniqueVisitor;

impl<'de> Visitor<'de> for UniqueVisitor {
    type Value = Value;

    fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str("a JSON value")
    }

    fn visit_unit<E>(self) -> Result<Value, E> {
        Ok(Value::Null)
    }
    fn visit_bool<E>(self, v: bool) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_i64<E>(self, v: i64) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_u64<E>(self, v: u64) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_f64<E: de::Error>(self, v: f64) -> Result<Value, E> {
        // The deserializer also calls this method on integer overflow. Never
        // return a rounded JSON-RPC identifier or a silently changed state.
        if !v.is_finite() || v.abs() >= 9_223_372_036_854_775_808.0 {
            return Err(E::custom("number out of range"));
        }
        Ok(v.into())
    }
    fn visit_str<E>(self, v: &str) -> Result<Value, E> {
        Ok(v.into())
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Value, A::Error> {
        let mut values = Vec::new();
        while let Some(Unique(value)) = seq.next_element()? {
            values.push(value);
        }
        Ok(Value::Array(values))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Value, A::Error> {
        let mut values = Map::new();
        while let Some(key) = map.next_key::<String>()? {
            if values.contains_key(&key) {
                return Err(de::Error::custom("duplicate field"));
            }
            values.insert(key, map.next_value::<Unique>()?.0);
        }
        Ok(Value::Object(values))
    }
}

pub fn parse(bytes: &[u8]) -> Result<Value, String> {
    let input = std::str::from_utf8(bytes).map_err(|_| "Invalid JSON. Use UTF-8 text.")?;
    serde_json::from_str::<Unique>(input)
        .map(|v| v.0)
        .map_err(|e| {
            let reason = e.to_string();
            if reason.starts_with("duplicate field") {
                "Duplicate JSON field.".into()
            } else if reason.starts_with("recursion limit") {
                "Invalid JSON. It is nested too deeply.".into()
            } else if reason.starts_with("number out of range") {
                "Invalid JSON. A number is too long or not finite.".into()
            } else {
                format!("Invalid JSON at line {}, column {}.", e.line(), e.column())
            }
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    #[test]
    fn reject_dubious_numbers_depth_and_invalid_text() {
        for bad in [
            "1e999",
            "-1e999",
            "NaN",
            "Infinity",
            "-Infinity",
            &"9".repeat(4301),
            "18446744073709551616",
            "-9223372036854775809",
            r#""\uD800""#,
        ] {
            assert!(parse(bad.as_bytes()).is_err());
        }
        assert!(parse(&[b'"', 0xff, b'"']).unwrap_err().contains("UTF-8"));
        assert!(parse(&vec![b'['; 200_000]).unwrap_err().contains("nested"));
        assert_eq!(
            parse(br#"{"question": CANARY}"#).unwrap_err(),
            "Invalid JSON at line 1, column 14."
        );
        assert_eq!(
            parse(br#"[{"a":false,"\u0061":true}]"#).unwrap_err(),
            "Duplicate JSON field."
        );
        assert_eq!(
            parse(br#"{"z":1,"a":2}"#).unwrap().to_string(),
            r#"{"z":1,"a":2}"#
        );
    }

    proptest! {
        #[test]
        fn repeated_keys_never_win(key in ".{0,50}", a in any::<i64>(), b in any::<u64>()) {
            let k = Value::String(key).to_string();
            let input = format!(r#"{{"questions":[{{{k}:{a},{k}:{b}}}]}}"#);
            prop_assert_eq!(parse(input.as_bytes()).unwrap_err(), "Duplicate JSON field.");
        }
    }
}
