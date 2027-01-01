//! Binary replies and worker pushes. `request` counts all Calls from one (per worker);
//! `stream` is the Body or sink id, or zero for a file read. Parts start at zero.
use std::io::{self, Error, ErrorKind, Read};

pub const CHUNK: usize = 96 * 1024;
pub const HEADER: usize = 32;

// NUL distinguishes binary from JSON, followed by magic, version and direction.
const PREFIX: &[u8; 7] = b"\0UNUM\x01\x01";

pub fn header(request: u64, stream: u64, part: u32, len: usize, last: bool) -> io::Result<[u8; HEADER]> {
    if request == 0 || len > CHUNK || (len == 0 && !(last && part == 0)) || (!last && part == u32::MAX) {
        return Err(Error::new(ErrorKind::InvalidInput, "invalid binary reply parameters"));
    }
    let mut bytes = [0; HEADER];
    bytes[..7].copy_from_slice(PREFIX);
    bytes[7] = u8::from(last);
    bytes[8..16].copy_from_slice(&request.to_be_bytes());
    bytes[16..24].copy_from_slice(&stream.to_be_bytes());
    bytes[24..28].copy_from_slice(&part.to_be_bytes());
    bytes[28..].copy_from_slice(&(len as u32).to_be_bytes());
    Ok(bytes)
}

/// A worker push is exactly one final frame after its JSON Call. Both ends
/// derive this header from the Call before writing or allocating payload bytes.
pub fn push_header(request: u64, stream: u64, len: usize) -> io::Result<[u8; HEADER]> {
    if stream == 0 {
        return Err(Error::new(ErrorKind::InvalidInput, "invalid push stream"));
    }
    let mut bytes = header(request, stream, 0, len, true)?;
    bytes[6] = 2; // worker → Core
    Ok(bytes)
}

/// Consume exactly one reply, leaving the next control message untouched.
pub fn read(reader: &mut impl Read, request: u64, stream: u64, limit: usize) -> io::Result<Vec<u8>> {
    let mut data = Vec::new();
    let mut part = 0;
    loop {
        let mut bytes = [0; HEADER];
        reader.read_exact(&mut bytes)?;
        let last = bytes[7] == 1;
        let len = u32::from_be_bytes(bytes[28..].try_into().unwrap()) as usize;
        // Compare the entire canonical header, including unknown flag bits.
        if header(request, stream, part, len, last).ok() != Some(bytes) {
            return Err(Error::new(ErrorKind::InvalidData, "invalid binary reply header"));
        }
        let remaining = limit - data.len();
        if len > remaining || (!last && len == remaining) {
            return Err(Error::new(ErrorKind::InvalidData, "binary reply exceeds limit"));
        }
        let start = data.len();
        data.try_reserve(len).map_err(Error::other)?;
        data.resize(start + len, 0);
        reader.read_exact(&mut data[start..])?;
        if last {
            return Ok(data);
        }
        part += 1; // header rejects a non-final u32::MAX.
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn push_has_a_distinct_direction_and_single_part() {
        let push = push_header(3, 9, CHUNK).unwrap();
        let mut expected = header(3, 9, 0, CHUNK, true).unwrap();
        expected[6] = 2;
        assert_eq!(push, expected);
        assert_eq!(read(&mut &push[..], 3, 9, CHUNK).unwrap_err().kind(), ErrorKind::InvalidData);
        assert!(push_header(0, 9, 1).is_err());
        assert!(push_header(3, 0, 1).is_err());
        assert!(push_header(3, 9, CHUNK + 1).is_err());
    }

    #[test]
    fn multipart_stops_before_json() {
        let mut wire = header(2, 7, 0, CHUNK, false).unwrap().to_vec();
        assert_eq!(wire[0], 0);
        wire.resize(HEADER + CHUNK, 0xff);
        wire.extend(header(2, 7, 1, 2, true).unwrap());
        wire.extend(b"\0\n{}\n");
        let mut input = wire.as_slice();
        let payload = read(&mut input, 2, 7, CHUNK + 2).unwrap();
        assert_eq!(&payload[..CHUNK], vec![0xff; CHUNK]);
        assert_eq!(&payload[CHUNK..], b"\0\n");
        assert_eq!(input, b"{}\n");
    }

    #[test]
    fn empty_only_as_single_final_part() {
        let empty = header(1, 0, 0, 0, true).unwrap();
        assert!(read(&mut &empty[..], 1, 0, 0).unwrap().is_empty());
        assert!(header(1, 0, 0, 0, false).is_err());
        assert!(header(1, 0, 1, 0, true).is_err());
        assert!(header(0, 0, 0, 1, true).is_err());
        assert!(header(1, 0, u32::MAX, 1, false).is_err());
        assert!(header(1, 0, 0, usize::MAX, true).is_err());
    }

    #[test]
    fn rejects_corrupt_fields_and_oversize_before_payload() {
        let valid = header(1, 0, 0, 1, true).unwrap();
        for i in 0..28 {
            let mut bad = valid;
            bad[i] ^= 2;
            assert_eq!(read(&mut &bad[..], 1, 0, 10).unwrap_err().kind(), ErrorKind::InvalidData);
        }
        let mut bad = valid;
        bad[28..].fill(0xff);
        assert_eq!(read(&mut &bad[..], 1, 0, usize::MAX).unwrap_err().kind(), ErrorKind::InvalidData);
    }

    #[test]
    fn checks_sequence_total_and_truncation() {
        let mut wire = header(1, 0, 0, 1, false).unwrap().to_vec();
        wire.push(42);
        for part in [0, 1, 2] {
            let mut input = wire.clone();
            input.extend(header(1, 0, part, 2, true).unwrap());
            let limit = if part == 1 { 2 } else { 3 };
            assert_eq!(read(&mut &input[..], 1, 0, limit).unwrap_err().kind(), ErrorKind::InvalidData);
        }
        wire.extend(header(1, 0, 1, 2, true).unwrap());
        wire.extend([1, 2]);
        for end in 0..wire.len() {
            assert_eq!(read(&mut &wire[..end], 1, 0, 3).unwrap_err().kind(), ErrorKind::UnexpectedEof);
        }
    }
}
