//! P-256 self-signed TLS identity for Helper Cast (`rustls` + `tokio-rustls`).

use rcgen::{CertificateParams, KeyPair, SanType};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use sha2::{Digest, Sha256};
use std::net::{IpAddr, Ipv4Addr};
use std::sync::{Arc, Once};

static CRYPTO_INIT: Once = Once::new();

pub fn ensure_rustls_crypto_provider() {
    CRYPTO_INIT.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

pub fn to_lower_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(char::from_digit((b >> 4) as u32, 16).unwrap_or('0'));
        out.push(char::from_digit((b & 0x0f) as u32, 16).unwrap_or('0'));
    }
    out
}

/// Generates a 32-byte pairing token from the OS CSPRNG (`/dev/urandom` on Unix).
pub fn random_token_32() -> Result<[u8; 32], String> {
    #[cfg(unix)]
    {
        use std::fs::File;
        use std::io::Read;
        let mut buf = [0u8; 32];
        File::open("/dev/urandom")
            .and_then(|mut f| f.read_exact(&mut buf))
            .map_err(|e| format!("CSPRNG read failed: {e}"))?;
        Ok(buf)
    }
    #[cfg(not(unix))]
    {
        Err("OS CSPRNG unavailable on this platform".to_string())
    }
}

pub struct CastTlsIdentity {
    pub cert_der: Vec<u8>,
    pub key_pkcs8_der: Vec<u8>,
    pub fingerprint_hex: String,
    pub server_config: Arc<rustls::ServerConfig>,
}

impl CastTlsIdentity {
    pub fn generate(san_ip: Ipv4Addr) -> Result<Self, String> {
        ensure_rustls_crypto_provider();
        let mut params = CertificateParams::new(Vec::<String>::new()).map_err(|e| e.to_string())?;
        params
            .subject_alt_names
            .push(SanType::IpAddress(IpAddr::V4(san_ip)));
        let key_pair = KeyPair::generate().map_err(|e| e.to_string())?;
        let cert = params.self_signed(&key_pair).map_err(|e| e.to_string())?;
        let cert_der = cert.der().to_vec();
        let key_pkcs8_der = key_pair.serialize_der();
        let fingerprint_hex = to_lower_hex(&Sha256::digest(&cert_der));

        #[allow(deprecated)]
        let mut cfg = rustls::ServerConfig::builder_with_protocol_versions(&[
            &rustls::version::TLS13,
            &rustls::version::TLS12,
        ])
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from(cert_der.clone())],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_pkcs8_der.clone())),
        )
        .map_err(|e| e.to_string())?;
        cfg.send_tls13_tickets = 0;
        Ok(Self {
            cert_der,
            key_pkcs8_der,
            fingerprint_hex,
            server_config: Arc::new(cfg),
        })
    }

    pub fn tls_acceptor(&self) -> tokio_rustls::TlsAcceptor {
        tokio_rustls::TlsAcceptor::from(Arc::clone(&self.server_config))
    }
}
