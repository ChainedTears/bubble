//! Datagram encryption: session u32 | counter u64 | ChaCha20-Poly1305(payload),
//! little-endian, with the 12-byte header authenticated.
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    ChaCha20Poly1305, Nonce,
};
use hkdf::Hkdf;
use sha2::Sha256;

#[derive(Clone, Copy)]
pub enum Direction {
    ClientToHost,
    HostToClient,
}

#[derive(Debug, PartialEq)]
pub enum MediaError {
    Truncated,
    WrongSession,
    Replayed,
    Forged,
}

const HEADER: usize = 12;
pub const OVERHEAD: usize = HEADER + 16;

fn cipher(master: &[u8; 32], direction: Direction) -> ChaCha20Poly1305 {
    let info: &[u8] = match direction {
        Direction::ClientToHost => b"bubble c2h",
        Direction::HostToClient => b"bubble h2c",
    };
    let mut key = [0u8; 32];
    Hkdf::<Sha256>::new(None, master).expand(info, &mut key).expect("32 bytes is a valid length");
    ChaCha20Poly1305::new(&key.into())
}

fn nonce(counter: u64) -> Nonce {
    let mut n = [0u8; 12];
    n[4..].copy_from_slice(&counter.to_le_bytes());
    n.into()
}

pub struct Sealer {
    session: u32,
    cipher: ChaCha20Poly1305,
    counter: u64,
}

impl Sealer {
    pub fn new(session: u32, master: &[u8; 32], direction: Direction) -> Self {
        Self { session, cipher: cipher(master, direction), counter: 0 }
    }

    pub fn seal(&mut self, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(payload.len() + OVERHEAD);
        out.extend(self.session.to_le_bytes());
        out.extend(self.counter.to_le_bytes());
        let sealed = self.cipher
            .encrypt(&nonce(self.counter), Payload { msg: payload, aad: &out })
            .expect("datagrams are far below the cipher's limit");
        self.counter += 1;
        out.extend(sealed);
        out
    }
}

pub struct Opener {
    session: u32,
    cipher: ChaCha20Poly1305,
    window: ReplayWindow,
}

impl Opener {
    pub fn new(session: u32, master: &[u8; 32], direction: Direction) -> Self {
        Self { session, cipher: cipher(master, direction), window: ReplayWindow::default() }
    }

    pub fn open(&mut self, packet: &[u8]) -> Result<Vec<u8>, MediaError> {
        if packet.len() < OVERHEAD {
            return Err(MediaError::Truncated);
        }
        let (header, sealed) = packet.split_at(HEADER);
        if header[..4] != self.session.to_le_bytes() {
            return Err(MediaError::WrongSession);
        }
        let counter = u64::from_le_bytes(header[4..].try_into().unwrap());
        if !self.window.would_accept(counter) {
            return Err(MediaError::Replayed);
        }
        let payload = self.cipher
            .decrypt(&nonce(counter), Payload { msg: sealed, aad: header })
            .map_err(|_| MediaError::Forged)?;
        self.window.record(counter); // only once authenticated
        Ok(payload)
    }
}

const WINDOW: u64 = 1024;

#[derive(Default)]
struct ReplayWindow {
    highest: Option<u64>,
    seen: [u64; (WINDOW / 64) as usize],
}

impl ReplayWindow {
    fn slot(c: u64) -> (usize, u64) {
        ((c % WINDOW / 64) as usize, 1 << (c % 64))
    }

    fn would_accept(&self, c: u64) -> bool {
        let (i, bit) = Self::slot(c);
        match self.highest {
            None => true,
            Some(h) if c > h => true,
            Some(h) => h - c < WINDOW && self.seen[i] & bit == 0,
        }
    }

    fn record(&mut self, c: u64) {
        if let Some(h) = self.highest.filter(|h| c > *h) {
            if c - h >= WINDOW {
                self.seen = Default::default();
            } else {
                for skipped in h + 1..=c {
                    let (i, bit) = Self::slot(skipped);
                    self.seen[i] &= !bit;
                }
            }
        }
        self.highest = Some(self.highest.map_or(c, |h| h.max(c)));
        let (i, bit) = Self::slot(c);
        self.seen[i] |= bit;
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;

    pub fn vector(name: &str) -> Vec<u8> {
        let all: serde_json::Value =
            serde_json::from_str(include_str!("../../../docs/vectors.json")).unwrap();
        let hex = all[name].as_str().unwrap_or_else(|| panic!("no vector {name}"));
        (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect()
    }

    #[test]
    fn matches_swift() {
        for (name, dir) in [("media_c2h", Direction::ClientToHost), ("media_h2c", Direction::HostToClient)] {
            let mut s = Sealer::new(0x01020304, &[9; 32], dir);
            s.seal(b"");
            assert_eq!(s.seal(b"packet"), vector(name));
        }
    }

    #[test]
    fn reordering_replay_and_tampering() {
        let mut s = Sealer::new(5, &[9; 32], Direction::HostToClient);
        let mut o = Opener::new(5, &[9; 32], Direction::HostToClient);
        let p: Vec<_> = (0..3000u32).map(|i| s.seal(&i.to_le_bytes())).collect();
        assert!(o.open(&p[1]).is_ok());
        assert!(o.open(&p[0]).is_ok());
        assert_eq!(o.open(&p[0]), Err(MediaError::Replayed));
        let mut bad = p[2].clone();
        bad[11] = 0xff; // forged counter must not move the window
        assert_eq!(o.open(&bad), Err(MediaError::Forged));
        assert!(o.open(&p[2]).is_ok());
        assert!(o.open(&p[2999]).is_ok());
        assert_eq!(o.open(&p[3]), Err(MediaError::Replayed));
        assert!(o.open(&p[2500]).is_ok());
        assert_eq!(o.open(&p[2500]), Err(MediaError::Replayed));
    }
}
