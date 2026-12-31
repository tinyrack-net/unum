use der::{
    asn1::{AnyRef, GeneralizedTime, UtcTime},
    Decode, Reader, SliceReader, Tag, Tagged,
};
use rustls::{
    pki_types::{CertificateDer, UnixTime},
    server::ParsedCertificate,
    CertificateError,
};
use CertificateError::{BadEncoding, Expired, NotValidYet};

fn seconds(t: AnyRef<'_>) -> der::Result<u64> {
    let d = match t.tag() {
        Tag::UtcTime => t.decode_as::<UtcTime>()?.to_unix_duration(),
        _ => t.decode_as::<GeneralizedTime>()?.to_unix_duration(),
    };
    Ok(d.as_secs())
}

// webpki checks the v3 structure but doesn't expose the validity fields.
fn interval(bytes: &[u8]) -> der::Result<(u64, u64)> {
    let cert = AnyRef::from_der(bytes)?;
    let mut outer = SliceReader::new(cert.value())?;
    let tbs = AnyRef::decode(&mut outer)?;
    let mut fields = SliceReader::new(tbs.value())?;
    // Explicit version, serial, signature algorithm and issuer.
    for _ in 0..4 {
        AnyRef::decode(&mut fields)?;
    }
    fields.sequence(|r| Ok((seconds(r.decode()?)?, seconds(r.decode()?)?)))
}

fn check_interval((start, end): (u64, u64), now: u64) -> Result<(), CertificateError> {
    if start > end {
        Err(BadEncoding)
    } else if now < start {
        Err(NotValidYet)
    } else if now > end {
        Err(Expired)
    } else {
        Ok(())
    }
}

pub(super) fn check(cert: &CertificateDer<'_>, now: UnixTime) -> Result<(), rustls::Error> {
    ParsedCertificate::try_from(cert)?;
    let bounds = interval(cert.as_ref()).map_err(|_| BadEncoding)?;
    check_interval(bounds, now.as_secs())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn inclusive_bounds() {
        assert_eq!(check_interval((10, 20), 9), Err(NotValidYet));
        assert_eq!(check_interval((10, 20), 10), Ok(()));
        assert_eq!(check_interval((10, 20), 20), Ok(()));
        assert_eq!(check_interval((10, 20), 21), Err(Expired));
        assert_eq!(check_interval((20, 10), 15), Err(BadEncoding));
    }
    #[test]
    fn der_dates() {
        let times=b"\x30\x30\x30\x2e\xa0\x03\x02\x01\x02\x02\x01\x01\x30\x00\x30\x00\x30\x20\x17\x0d491231235959Z\x18\x0f20500101000000Z";
        let mut bytes = times.to_vec();
        assert_eq!(interval(&bytes).unwrap(), (2524607999, 2524608000));
        *bytes.last_mut().unwrap() = b'X';
        assert!(interval(&bytes).is_err());
        assert!(interval(&bytes[..20]).is_err());
    }
}
