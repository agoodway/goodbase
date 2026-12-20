use super::Code;
use serde::de::{self, DeserializeSeed, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};
use std::{
    fmt,
    io::{self, ErrorKind, Read, Write},
    os::unix::net::UnixStream,
    time::{Duration, Instant},
};

const REQUEST: usize = 4096;
const RESPONSE: usize = 65536;

pub(super) fn remaining(deadline: Instant) -> Result<Duration, Code> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|d| !d.is_zero())
        .ok_or(Code::Timeout)
}

fn io_error(error: io::Error, partial: bool) -> Code {
    match error.kind() {
        ErrorKind::TimedOut | ErrorKind::WouldBlock => Code::Timeout,
        _ if partial => Code::ProtocolError,
        _ => Code::Disconnected,
    }
}

fn read(
    stream: &mut UnixStream,
    deadline: Instant,
    mut buf: &mut [u8],
    mut partial: bool,
) -> Result<(), Code> {
    while !buf.is_empty() {
        stream
            .set_read_timeout(Some(remaining(deadline)?))
            .map_err(|_| Code::Unavailable)?;
        let n = stream.read(buf).map_err(|e| io_error(e, partial))?;
        if n == 0 {
            return Err(if partial {
                Code::ProtocolError
            } else {
                Code::Disconnected
            });
        }
        buf = &mut buf[n..];
        partial = true;
    }
    Ok(())
}

pub(super) fn exchange(
    stream: &mut UnixStream,
    deadline: Instant,
    request: &Value,
) -> Result<Value, Code> {
    let mut bytes = vec![0; 4];
    serde_json::to_writer(&mut bytes, request).map_err(|_| Code::InvalidRequest)?;
    let len = bytes.len() - 4;
    decode(&bytes[4..], REQUEST, 8).map_err(|_| Code::InvalidRequest)?;
    bytes[..4].copy_from_slice(&(len as u32).to_be_bytes());
    let mut pending = bytes.as_slice();
    while !pending.is_empty() {
        stream
            .set_write_timeout(Some(remaining(deadline)?))
            .map_err(|_| Code::Unavailable)?;
        let n = stream.write(pending).map_err(|e| io_error(e, false))?;
        if n == 0 {
            return Err(Code::Disconnected);
        }
        pending = &pending[n..];
    }
    let mut header = [0; 4];
    read(stream, deadline, &mut header, false)?;
    let len = u32::from_be_bytes(header) as usize;
    if !(1..=RESPONSE).contains(&len) {
        return Err(Code::ProtocolError);
    }
    let mut body = vec![0; len];
    read(stream, deadline, &mut body, true)?;
    use rustix::net::{RecvFlags, recv};
    if let Ok((_, n)) = recv(
        &*stream,
        &mut [0u8; 1],
        RecvFlags::DONTWAIT | RecvFlags::PEEK,
    ) && n > 0
    {
        return Err(Code::ProtocolError);
    }
    decode(&body, RESPONSE, 16)
}

fn decode(body: &[u8], limit: usize, depth: u8) -> Result<Value, Code> {
    if body.len() > limit {
        return Err(Code::ProtocolError);
    }
    let mut decoder = serde_json::Deserializer::from_slice(body);
    let value = Strict(depth)
        .deserialize(&mut decoder)
        .map_err(|_| Code::ProtocolError)?;
    decoder.end().map_err(|_| Code::ProtocolError)?;
    if !value.is_object() {
        return Err(Code::ProtocolError);
    }
    Ok(value)
}

// Value's ordinary deserializer silently overwrites duplicate keys. Count
// containers from the outer object and check decoded keys before insertion.
#[derive(Clone, Copy)]
struct Strict(u8);
impl Strict {
    fn child<E: de::Error>(self) -> Result<Self, E> {
        self.0
            .checked_sub(1)
            .map(Self)
            .ok_or_else(|| E::custom("depth"))
    }
}
impl<'de> DeserializeSeed<'de> for Strict {
    type Value = Value;
    fn deserialize<D: de::Deserializer<'de>>(self, d: D) -> Result<Value, D::Error> {
        d.deserialize_any(self)
    }
}
impl<'de> Visitor<'de> for Strict {
    type Value = Value;
    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a Runtime JSON value")
    }
    fn visit_unit<E>(self) -> Result<Value, E> {
        Ok(Value::Null)
    }
    fn visit_bool<E>(self, v: bool) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_str<E>(self, v: &str) -> Result<Value, E> {
        Ok(v.into())
    }
    fn visit_u64<E: de::Error>(self, v: u64) -> Result<Value, E> {
        self.visit_i64(i64::try_from(v).map_err(|_| E::custom("integer"))?)
    }
    fn visit_i64<E: de::Error>(self, v: i64) -> Result<Value, E> {
        if v.unsigned_abs() > 9_007_199_254_740_991 {
            return Err(E::custom("integer"));
        }
        Ok(v.into())
    }
    fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Value, M::Error> {
        let child = self.child()?;
        let mut object = Map::new();
        while let Some(key) = map.next_key::<String>()? {
            if object.contains_key(&key) {
                return Err(de::Error::custom("duplicate key"));
            }
            object.insert(key, map.next_value_seed(child)?);
        }
        Ok(Value::Object(object))
    }
    fn visit_seq<S: SeqAccess<'de>>(self, mut seq: S) -> Result<Value, S::Error> {
        let child = self.child()?;
        let mut list = Vec::new();
        while let Some(item) = seq.next_element_seed(child)? {
            list.push(item);
        }
        Ok(Value::Array(list))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn wire_limits_and_strict_objects() {
        for (body, limit, depth, ok) in [
            (
                include_bytes!("../../../tests/fixtures/wire/requests/at_limit.json").as_slice(),
                REQUEST,
                8,
                true,
            ),
            (
                include_bytes!("../../../tests/fixtures/wire/responses/at_limit.json"),
                RESPONSE,
                16,
                true,
            ),
            (
                include_bytes!("../../../tests/fixtures/wire/invalid/oversized_request.json"),
                REQUEST,
                8,
                false,
            ),
            (
                include_bytes!("../../../tests/fixtures/wire/invalid/oversized_response.json"),
                RESPONSE,
                16,
                false,
            ),
        ] {
            assert_eq!(body.len(), limit + usize::from(!ok));
            assert_eq!(decode(body, limit, depth).is_ok(), ok);
        }
        assert!(
            decode(
                include_bytes!("../../../tests/fixtures/wire/invalid/duplicate.json"),
                REQUEST,
                8
            )
            .is_err()
        );
        for depth in [8, 16] {
            for n in [depth - 1, depth] {
                let body = format!("{{\"key\":{}{}}}", "[".repeat(n), "]".repeat(n));
                assert_eq!(
                    decode(body.as_bytes(), REQUEST, depth as u8).is_ok(),
                    n < depth
                );
            }
        }
    }
}
