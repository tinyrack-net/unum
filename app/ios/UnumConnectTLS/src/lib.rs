mod certificate;
mod validity;
use rustls::{
    pki_types::CertificateDer,
    sign::{CertifiedKey, Signer, SigningKey, SingleCertAndKey},
    ClientConfig, Error, SignatureAlgorithm, SignatureScheme,
};
use std::{ffi::c_void, ptr::NonNull, sync::Arc};
const P256: SignatureScheme = SignatureScheme::ECDSA_NISTP256_SHA256;
extern "C" {
    fn probe_retain(k: *mut c_void) -> i32;
    fn probe_release(k: *mut c_void);
    fn probe_sign(k: *mut c_void, m: *const u8, n: usize, out: *mut u8) -> i32;
}
struct Handle(NonNull<c_void>);
// Immutable retained SecKey, shared across rustls worker threads.
unsafe impl Send for Handle {}
unsafe impl Sync for Handle {}
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe { probe_release(self.0.as_ptr()) }
    }
}
trait Backend: Send + Sync {
    fn der(&self, msg: &[u8]) -> Result<Vec<u8>, Error>;
}
impl Backend for Handle {
    fn der(&self, msg: &[u8]) -> Result<Vec<u8>, Error> {
        let mut buf = [0; 72];
        let n = unsafe { probe_sign(self.0.as_ptr(), msg.as_ptr(), msg.len(), buf.as_mut_ptr()) };
        if !(8..=72).contains(&n) {
            return Err(Error::General("SecKey signing failed".into()));
        }
        Ok(buf[..n as usize].to_vec())
    }
}
#[derive(Clone)]
struct Key(Arc<dyn Backend>, Arc<AtomicBool>);
impl std::fmt::Debug for Key {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("P256")
    }
}
impl SigningKey for Key {
    fn algorithm(&self) -> SignatureAlgorithm {
        SignatureAlgorithm::ECDSA
    }
    fn choose_scheme(&self, s: &[SignatureScheme]) -> Option<Box<dyn Signer>> {
        if s.contains(&P256) {
            Some(Box::new(self.clone()))
        } else {
            None
        }
    }
}
impl Signer for Key {
    fn scheme(&self) -> SignatureScheme {
        P256
    }
    fn sign(&self, m: &[u8]) -> Result<Vec<u8>, Error> {
        let sig = self.0.der(m)?;
        self.1.store(true, Ordering::Release);
        Ok(sig)
    }
}
use rustls::{
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto,
    pki_types::{ServerName, UnixTime},
    ClientConnection, DigitallySignedStruct,
};
use std::{
    collections::HashMap,
    io::{Read, Write},
    sync::{
        atomic::{AtomicBool, Ordering},
        LazyLock, Mutex,
    },
};
#[derive(Debug)]
struct Pin([u8; 32]);
impl ServerCertVerifier for Pin {
    fn verify_server_cert(
        &self,
        c: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, Error> {
        if ring::digest::digest(&ring::digest::SHA256, c.as_ref()).as_ref() != self.0 {
            return Err(Error::InvalidCertificate(rustls::CertificateError::ApplicationVerificationFailure));
        }
        validity::check(c, now)?;
        Ok(ServerCertVerified::assertion())
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        crypto::ring::default_provider().signature_verification_algorithms.supported_schemes()
    }
    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        Err(Error::General("TLS12 disabled".into()))
    }
    fn verify_tls13_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        s: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        crypto::verify_tls13_signature(
            m,
            c,
            s,
            &crypto::ring::default_provider().signature_verification_algorithms,
        )
    }
}
struct Session {
    tls: ClientConnection,
    signed: Arc<AtomicBool>,
    closed: bool,
}
const INVALID: i32 = -1;
const STALE: i32 = -2;
const BUSY: i32 = -3;
const FAILED: i32 = -4;
const EARLY: i32 = -5;
type R<T> = Result<T, i32>;
struct Output {
    wire: Vec<u8>,
    plain: Vec<u8>,
}
impl Session {
    fn start(
        name: ServerName<'static>,
        leaf: Vec<u8>,
        backend: Arc<dyn Backend>,
        verify: Arc<dyn ServerCertVerifier>,
    ) -> R<Self> {
        let signed = Arc::new(AtomicBool::new(false));
        let cert = CertifiedKey::new(vec![leaf.into()], Arc::new(Key(backend, signed.clone())));
        let mut config = ClientConfig::builder_with_provider(Arc::new(crypto::ring::default_provider()))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|_| FAILED)?
            .dangerous()
            .with_custom_certificate_verifier(verify)
            .with_client_cert_resolver(Arc::new(SingleCertAndKey::from(cert)));
        config.resumption = rustls::client::Resumption::disabled();
        let tls = ClientConnection::new(Arc::new(config), name).map_err(|_| FAILED)?;
        Ok(Self { tls, signed, closed: false })
    }
    fn step(&mut self, op: Op, mut bytes: &[u8]) -> R<Output> {
        let mut out = Output { wire: vec![], plain: vec![] };
        let c = &mut self.tls;
        if self.closed && !matches!(op, Op::Close) {
            return Err(STALE);
        }
        match op {
            Op::Open => (),
            Op::Close => c.send_close_notify(),
            Op::Write => {
                if c.is_handshaking() {
                    return Err(EARLY);
                }
                c.writer().write_all(bytes).map_err(|_| FAILED)?;
            }
            Op::Receive => {
                while !bytes.is_empty() {
                    if c.read_tls(&mut bytes).map_err(|_| FAILED)? == 0 {
                        return Err(FAILED);
                    }
                    let state = c.process_new_packets().map_err(|_| FAILED)?;
                    if !c.is_handshaking() && !self.signed.load(Ordering::Acquire) {
                        return Err(FAILED);
                    }
                    let start = out.plain.len();
                    out.plain.resize(start + state.plaintext_bytes_to_read(), 0);
                    c.reader().read_exact(&mut out.plain[start..]).map_err(|_| FAILED)?;
                    if state.peer_has_closed() {
                        self.closed = true;
                        break;
                    }
                }
            }
        }
        while c.wants_write() {
            if c.write_tls(&mut out.wire).map_err(|_| FAILED)? == 0 {
                return Err(FAILED);
            }
        }
        Ok(out)
    }
}
#[derive(Clone, Copy)]
enum Op {
    Open,
    Receive,
    Write,
    Close,
}
type Slot = Arc<Mutex<Option<Session>>>;
static TABLE: LazyLock<Mutex<(u64, HashMap<u64, Slot>)>> = LazyLock::new(|| Mutex::new((0, HashMap::new())));
type Emit = unsafe extern "C" fn(*mut c_void, u64, i32, *const u8, usize, *const u8, usize);
fn run(id: u64, op: Op, b: &[u8], cb: Emit, ctx: *mut c_void) -> R<()> {
    let slot = TABLE.lock().unwrap().1.get(&id).cloned().ok_or(STALE)?;
    let mut guard = slot.try_lock().map_err(|_| BUSY)?;
    let s = guard.as_mut().ok_or(STALE)?;
    let result = s.step(op, b);
    let end = matches!(op, Op::Close);
    let state = if end {
        3
    } else if s.closed {
        2
    } else if s.tls.is_handshaking() {
        0
    } else {
        1
    };
    if end || matches!(result, Err(FAILED)) {
        TABLE.lock().unwrap().1.remove(&id);
        *guard = None;
    }
    let o = result?;
    unsafe { cb(ctx, id, state, o.wire.as_ptr(), o.wire.len(), o.plain.as_ptr(), o.plain.len()) };
    Ok(())
}
fn insert(s: Session, cb: Emit, ctx: *mut c_void) -> R<()> {
    let id = {
        let mut t = TABLE.lock().unwrap();
        t.0 = t.0.checked_add(1).ok_or(FAILED)?;
        let id = t.0;
        t.1.insert(id, Arc::new(Mutex::new(Some(s))));
        id
    };
    run(id, Op::Open, &[], cb, ctx)
}
unsafe fn input<'a>(p: *const u8, n: usize, max: usize) -> R<&'a [u8]> {
    if p.is_null() || n == 0 || n > max {
        return Err(INVALID);
    }
    Ok(unsafe { std::slice::from_raw_parts(p, n) })
}
fn boundary(f: impl FnOnce() -> R<()> + std::panic::UnwindSafe) -> i32 {
    std::panic::catch_unwind(f).unwrap_or(Err(-6)).err().unwrap_or(0)
}
#[no_mangle]
unsafe extern "C" fn ib_open(
    key: *mut c_void,
    leaf: *const u8,
    n: usize,
    pin: *const u8,
    pn: usize,
    host: *const u8,
    hn: usize,
    cb: Option<Emit>,
    ctx: *mut c_void,
) -> i32 {
    boundary(|| {
        let cb = cb.ok_or(INVALID)?;
        let name = ServerName::try_from(std::str::from_utf8(input(host, hn, 253)?).map_err(|_| INVALID)?)
            .map_err(|_| INVALID)?
            .to_owned();
        let pin = Pin(input(pin, pn, 32)?.try_into().map_err(|_| INVALID)?);
        let leaf = input(leaf, n, 65535)?.to_vec();
        validity::check(&CertificateDer::from(leaf.as_slice()), UnixTime::now()).map_err(|_| INVALID)?;
        let raw = NonNull::new(key).ok_or(INVALID)?;
        if probe_retain(key) != 1 {
            return Err(INVALID);
        }
        insert(Session::start(name, leaf, Arc::new(Handle(raw)), Arc::new(pin))?, cb, ctx)
    })
}
#[no_mangle]
unsafe extern "C" fn ib_receive(id: u64, p: *const u8, n: usize, cb: Option<Emit>, ctx: *mut c_void) -> i32 {
    boundary(|| run(id, Op::Receive, input(p, n, 65536)?, cb.ok_or(INVALID)?, ctx))
}
#[no_mangle]
unsafe extern "C" fn ib_write(id: u64, p: *const u8, n: usize, cb: Option<Emit>, ctx: *mut c_void) -> i32 {
    boundary(|| run(id, Op::Write, input(p, n, 16384)?, cb.ok_or(INVALID)?, ctx))
}
#[no_mangle]
unsafe extern "C" fn ib_close(id: u64, cb: Option<Emit>, ctx: *mut c_void) -> i32 {
    boundary(|| run(id, Op::Close, &[], cb.ok_or(INVALID)?, ctx))
}

#[cfg(test)]
#[test]
fn pin_and_time_are_both_required() {
    // Structural DER only: no actual key, signature or TLS handshake.
    let leaf = CertificateDer::from(&b"\x30\x3a\x30\x32\xa0\x03\x02\x01\x02\x02\x01\x01\x30\x00\x30\x00\x30\x20\x17\x0d491231235959Z\x18\x0f20500101000000Z\x30\x00\x30\x00\x30\x00\x03\x02\x00\x00"[..]);
    let hash = ring::digest::digest(&ring::digest::SHA256, leaf.as_ref());
    let pin = Pin(hash.as_ref().try_into().unwrap());
    let name = ServerName::try_from("example.invalid").unwrap();
    let verify = |p: &Pin, sec| {
        p.verify_server_cert(
            &leaf,
            &[],
            &name,
            &[],
            UnixTime::since_unix_epoch(std::time::Duration::from_secs(sec)),
        )
    };
    assert!(verify(&pin, 2524607999).is_ok());
    assert!(verify(&pin, 2524608000).is_ok());
    assert!(verify(&pin, 2524607998).is_err());
    assert!(verify(&pin, 2524608001).is_err());
    assert!(verify(&Pin([0; 32]), 2524608000).is_err());
}
