//! Shared strict framing for client commands, planner envelopes and adapter replies.
use anyhow::Result;
use serde::de::{self, DeserializeSeed, Visitor};
use serde_json::Value;

// Value's default deserializer silently keeps the last occurrence of a key.
// A protocol frame must have just one interpretation, including nested schemas.
struct Frame;

impl<'de> DeserializeSeed<'de> for Frame {
    type Value = Value;
    fn deserialize<D: de::Deserializer<'de>>(self, d: D) -> Result<Value, D::Error> {
        d.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for Frame {
    type Value = Value;
    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a JSON value with unique object keys")
    }
    fn visit_map<A: de::MapAccess<'de>>(self, mut map: A) -> Result<Value, A::Error> {
        let mut fields = serde_json::Map::new();
        while let Some(key) = map.next_key::<String>()? {
            if fields.insert(key, map.next_value_seed(Frame)?).is_some() {
                return Err(de::Error::custom("Duplicate field"));
            }
        }
        Ok(Value::Object(fields))
    }
    fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Value, A::Error> {
        let mut items = Vec::new();
        while let Some(item) = seq.next_element_seed(Frame)? {
            items.push(item);
        }
        Ok(Value::Array(items))
    }
    fn visit_str<E>(self, v: &str) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_unit<E>(self) -> Result<Value, E> {
        Ok(Value::Null)
    }
    fn visit_bool<E>(self, v: bool) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_u64<E>(self, v: u64) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_i64<E>(self, v: i64) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_f64<E>(self, v: f64) -> Result<Value, E> {
        Ok(v.into())
    }
}

pub(crate) fn parse(bytes: &[u8]) -> Result<Value> {
    let mut decoder = serde_json::Deserializer::from_slice(bytes);
    Frame
        .deserialize(&mut decoder)
        .and_then(|value| decoder.end().map(|_| value))
        .map_err(|_| anyhow::anyhow!("Malformed or ambiguous JSON"))
}

// Recovery may never reinterpret a complete object with trailing data, or a
// duplicate key (including one nested inside an unfinished object).
pub(crate) fn recoverable(bytes: &[u8]) -> bool {
    let mut decoder = serde_json::Deserializer::from_slice(bytes);
    match Frame.deserialize(&mut decoder) {
        Ok(_) => false,
        Err(e) => !e.to_string().contains("Duplicate field"),
    }
}
