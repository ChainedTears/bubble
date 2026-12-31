//! Control channel handshake: Noise IK, plus psk2 while pairing.
use snow::{Builder, Error, HandshakeState};

pub const PROLOGUE: &[u8] = b"bubble/1";

fn builder<'a>(identity: &'a [u8], psk: Option<&'a [u8; 32]>) -> Result<Builder<'a>, Error> {
    let name = if psk.is_some() {
        "Noise_IKpsk2_25519_ChaChaPoly_SHA256"
    } else {
        "Noise_IK_25519_ChaChaPoly_SHA256"
    };
    let b = Builder::new(name.parse()?).local_private_key(identity).prologue(PROLOGUE);
    Ok(match psk {
        Some(psk) => b.psk(2, psk),
        None => b,
    })
}

pub fn host(identity: &[u8; 32], psk: Option<&[u8; 32]>) -> Result<HandshakeState, Error> {
    builder(identity, psk)?.build_responder()
}

pub fn client(identity: &[u8; 32], host: &[u8; 32], psk: Option<&[u8; 32]>) -> Result<HandshakeState, Error> {
    builder(identity, psk)?.remote_public_key(host).build_initiator()
}

/// The public half of a private key.
pub fn public(private: &[u8; 32]) -> [u8; 32] {
    use snow::resolvers::{CryptoResolver, DefaultResolver};
    let mut dh = DefaultResolver.resolve_dh(&snow::params::DHChoice::Curve25519).expect("X25519 is built in");
    dh.set(private);
    dh.pubkey().try_into().expect("32 bytes")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::tests::vector;

    #[test]
    fn matches_swift() {
        for (name, psk) in [("ik", None), ("ikpsk2", Some(&[5u8; 32]))] {
            let mut h = builder(&[2; 32], psk).unwrap()
                .fixed_ephemeral_key_for_testing_only(&[4; 32]).build_responder().unwrap();
            let mut buf = [0u8; 256];
            let n = h.read_message(&vector(&format!("{name}_m1")), &mut buf).unwrap();
            assert_eq!(&buf[..n], b"hello");
            let n = h.write_message(b"welcome", &mut buf).unwrap();
            assert_eq!(buf[..n], vector(&format!("{name}_m2")));
            assert_eq!(h.get_handshake_hash(), vector(&format!("{name}_hash")));
            let mut t = h.into_transport_mode().unwrap();
            let n = t.write_message(b"frame", &mut buf).unwrap();
            assert_eq!(buf[..n], vector(&format!("{name}_h2c0")));
        }
    }
}
