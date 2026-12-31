//! The code under the QR code. The format is described in TypedCode.swift.
use sha2::{Digest, Sha256};

const LETTERS: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

#[derive(Clone, Copy, PartialEq, Debug)]
pub struct TypedCode { pub local: Option<u32>, pub tailscale: Option<u32>, secret: u64 }

fn is_tailscale(a: u32) -> bool { a >> 22 == 0x6440_0000 >> 22 }

impl TypedCode {
    pub fn with(local: Option<u32>, tailscale: Option<u32>, secret: u64) -> Self { Self { local, tailscale, secret: secret & 0xFF_FFFF_FFFF } }

    /// None if none of the addresses fits, as with a name or IPv6 alone.
    pub fn new(addresses: &[String]) -> Option<Self> {
        let all: Vec<u32> = addresses.iter().filter_map(|a| a.parse::<std::net::Ipv4Addr>().ok().map(u32::from)).collect();
        let (far, near) = (all.iter().copied().find(|a| is_tailscale(*a)), all.iter().copied().find(|a| !is_tailscale(*a)));
        if near.is_none() && far.is_none() { return None }
        Some(Self::with(near, far, u64::from_le_bytes(crate::server::random())))
    }

    pub fn addresses(&self) -> Vec<String> {
        [self.local, self.tailscale].into_iter().flatten().map(|a| std::net::Ipv4Addr::from(a).to_string()).collect()
    }

    fn body(&self) -> [u8; 12] {
        let head = (self.local.is_some() as u64) << 63 | (self.tailscale.is_some() as u64) << 62
            | (self.local.unwrap_or(0) as u64) << 30 | ((self.tailscale.unwrap_or(0) & 0x3F_FFFF) as u64) << 8 | self.secret >> 32;
        let mut b = [0; 12];
        b[..8].copy_from_slice(&head.to_be_bytes());
        b[8..].copy_from_slice(&(self.secret as u32).to_be_bytes());
        b
    }
    fn whole(&self) -> u128 {
        let b = self.body();
        b.iter().fold(0u128, |n, x| n << 8 | *x as u128) << 4 | (Sha256::digest(b)[0] >> 4) as u128
    }

    pub fn text(&self) -> String {
        let n = self.whole();
        let all: Vec<u8> = (0..20).map(|i| LETTERS[(n >> (95 - 5 * i) & 31) as usize]).collect();
        all.chunks(5).map(|c| std::str::from_utf8(c).unwrap()).collect::<Vec<_>>().join("-")
    }

    pub fn parse(typed: &str) -> Option<Self> {
        let clean: Vec<u8> = typed.to_uppercase().bytes().filter(|c| !c.is_ascii_whitespace() && *c != b'-')
            .map(|c| match c { b'O' => b'0', b'I' | b'L' => b'1', c => c }).collect();
        if clean.len() != 20 { return None }
        let mut n = 0u128;
        for c in clean { n = n << 5 | LETTERS.iter().position(|l| *l == c)? as u128 }
        let bits = |low: u32, count: u32| (n >> low & ((1u128 << count) - 1)) as u64;
        let c = Self::with((bits(99, 1) == 1).then(|| bits(66, 32) as u32), (bits(98, 1) == 1).then(|| 0x6440_0000 | bits(44, 22) as u32), bits(4, 40));
        (bits(98, 2) != 0 && c.whole() == n).then_some(c)
    }

    pub fn key(&self) -> [u8; 32] { pbkdf2::pbkdf2_hmac_array::<Sha256, 32>(&self.body(), b"bubble typed code 1", 200_000) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::tests::vector;

    #[test]
    fn matches_swift() {
        let c = TypedCode::with(Some(0xC0A8_0114), Some(0x6465_6667), 0x12_3456_789A);
        assert_eq!(c.text().as_bytes(), vector("code_text"));
        assert_eq!(c.key().to_vec(), vector("code_key"));
        assert_eq!(c.addresses(), ["192.168.1.20", "100.101.102.103"]);
    }

    #[test]
    fn survives_typing() {
        for a in [vec!["pc.local", "192.168.1.20", "100.101.102.103"], vec!["10.0.0.5"], vec!["100.64.0.1"]] {
            let c = TypedCode::new(&a.iter().map(|s| s.to_string()).collect::<Vec<_>>()).unwrap();
            assert_eq!(TypedCode::parse(&c.text().to_lowercase().replace('-', " ")), Some(c));
        }
        assert_eq!(TypedCode::new(&["pc.local".into()]), None);
        assert_eq!(TypedCode::parse("ABC"), None);
    }
}
