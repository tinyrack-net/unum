use super::*;
use rcgen::{CertificateParams, ExtendedKeyUsagePurpose, KeyUsagePurpose, PublicKeyData};
use ring::signature::{UnparsedPublicKey, ECDSA_P256_SHA256_ASN1};
use time::{Duration, OffsetDateTime};

struct External<'a> {
    point: &'a [u8; 65],
    backend: &'a dyn Backend,
}
impl PublicKeyData for External<'_> {
    fn der_bytes(&self) -> &[u8] {
        self.point
    }
    fn algorithm(&self) -> &'static rcgen::SignatureAlgorithm {
        &rcgen::PKCS_ECDSA_P256_SHA256
    }
}
impl rcgen::SigningKey for External<'_> {
    fn sign(&self, msg: &[u8]) -> Result<Vec<u8>, rcgen::Error> {
        let signature = self.backend.der(msg).map_err(|_| rcgen::Error::RemoteKeyError)?;
        // Check the exact rcgen message against the public point before issuing.
        UnparsedPublicKey::new(&ECDSA_P256_SHA256_ASN1, self.point)
            .verify(msg, &signature)
            .map_err(|_| rcgen::Error::RemoteKeyError)?;
        Ok(signature)
    }
}
fn issue(key: &impl rcgen::SigningKey) -> R<Vec<u8>> {
    let now = OffsetDateTime::now_utc();
    let mut params = CertificateParams::default();
    params.not_before = now - Duration::minutes(5);
    params.not_after = now + Duration::days(365);
    params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
    let leaf = params.self_signed(key).map_err(|_| FAILED)?;
    validity::check(leaf.der(), UnixTime::now()).map_err(|_| FAILED)?;
    Ok(leaf.der().to_vec())
}
#[no_mangle]
unsafe extern "C" fn ib_issue(
    key: *mut c_void,
    point: *const u8,
    n: usize,
    out: *mut u8,
    capacity: usize,
    written: *mut usize,
) -> i32 {
    boundary(|| {
        if written.is_null() || out.is_null() || capacity < 4096 {
            return Err(INVALID);
        }
        *written = 0;
        let point: &[u8; 65] = input(point, n, 65)?.try_into().map_err(|_| INVALID)?;
        let raw = NonNull::new(key).ok_or(INVALID)?;
        if point[0] != 4 || probe_retain(key) != 1 {
            return Err(INVALID);
        }
        let handle = Handle(raw);
        let leaf = issue(&External { point, backend: &handle })?;
        if leaf.len() > 4096 {
            return Err(FAILED);
        }
        std::ptr::copy_nonoverlapping(leaf.as_ptr(), out, leaf.len());
        *written = leaf.len();
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Mock;
    impl PublicKeyData for Mock {
        fn der_bytes(&self) -> &[u8] {
            &[4; 65]
        }
        fn algorithm(&self) -> &'static rcgen::SignatureAlgorithm {
            &rcgen::PKCS_ECDSA_P256_SHA256
        }
    }
    impl rcgen::SigningKey for Mock {
        fn sign(&self, msg: &[u8]) -> Result<Vec<u8>, rcgen::Error> {
            assert!(!msg.is_empty());
            Ok(vec![0; 64]) // deliberately not a signature
        }
    }
    impl Backend for Mock {
        fn der(&self, _: &[u8]) -> Result<Vec<u8>, Error> {
            Ok(vec![0; 64])
        }
    }
    #[test]
    fn mock_rcgen_leaf_structure_only() {
        assert!(!issue(&Mock).unwrap().is_empty());
    }
    #[test]
    fn reject_mock_signature() {
        assert!(issue(&External { point: &[4; 65], backend: &Mock }).is_err());
    }
}
