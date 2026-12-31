//! Splits encoded frames into datagram payloads. Layout: see VideoPackets.swift.
use crate::{fec, media};
use std::collections::BTreeMap;

pub const KIND: u8 = 1;
const HEADER: usize = 20;
/// Fits a 1280-byte MTU after IPv6, UDP and encryption.
const MAX_SHARD: usize = 1280 - 40 - 8 - media::OVERHEAD - HEADER;
const MAX_DATA_SHARDS: usize = 180;
pub const MAX_FRAME: usize = 8 << 20;

pub fn split(frame: &[u8], id: u32, keyframe: bool, capture_ms: u32, redundancy: f64) -> Vec<Vec<u8>> {
    assert!(!frame.is_empty() && frame.len() <= MAX_FRAME);
    let shards = frame.len().div_ceil(MAX_SHARD);
    let size = frame.len().div_ceil(shards);
    let blocks = shards.div_ceil(MAX_DATA_SHARDS);
    let mut pieces = (0..shards).map(|i| {
        let start = (i * size).min(frame.len());
        let mut s = frame[start..(start + size).min(frame.len())].to_vec();
        s.resize(size, 0);
        s
    });
    let mut out = Vec::with_capacity(shards + shards / 4);
    for block in 0..blocks {
        let k = shards / blocks + usize::from(block < shards % blocks);
        let data: Vec<_> = pieces.by_ref().take(k).collect();
        let m = if redundancy <= 0.0 { 0 } else {
            ((k as f64 * redundancy).ceil() as usize).clamp(1, fec::MAX_SHARDS - k)
        };
        for (i, shard) in data.iter().chain(&fec::parity(&data, m)).enumerate() {
            let mut p = Vec::with_capacity(HEADER + size);
            p.extend([KIND, keyframe as u8]);
            p.extend(id.to_le_bytes());
            p.extend([block as u8, blocks as u8, i as u8, k as u8, m as u8, 0]);
            p.extend((frame.len() as u32).to_le_bytes());
            p.extend(capture_ms.to_le_bytes());
            p.extend(shard);
            out.push(p);
        }
    }
    out
}

/// The phone's camera uses the same layout under its own number.
pub const CAMERA: u8 = 6;
/// A missing frame is given up once a frame this many newer is complete.
const PATIENCE: u32 = 2;
const MAX_PENDING: usize = 32;

#[derive(Clone, Debug, PartialEq)]
pub struct Frame { pub id: u32, pub keyframe: bool, pub data: Vec<u8> }

struct Block { shards: Vec<Option<Vec<u8>>>, received: usize, data: Option<Vec<Vec<u8>>> }
struct Pending { length: usize, keyframe: bool, blocks: Vec<Option<Block>> }
impl Pending { fn complete(&self) -> bool { self.blocks.iter().all(|b| b.as_ref().is_some_and(|b| b.data.is_some())) } }

/// Rebuilds frames in decode order; see VideoAssembler in VideoPackets.swift.
pub struct Assembler { kind: u8, pending: BTreeMap<u32, Pending>, next: Option<u32>, pub needs_keyframe: bool }

impl Assembler {
    pub fn new(kind: u8) -> Self { Self { kind, pending: BTreeMap::new(), next: None, needs_keyframe: true } }

    pub fn receive(&mut self, p: &[u8]) -> Vec<Frame> {
        if p.len() <= HEADER || p[0] != self.kind { return vec![] }
        let word = |i: usize| u32::from_le_bytes(p[i..i + 4].try_into().unwrap());
        let (id, length, keyframe) = (word(2), word(12) as usize, p[1] & 1 == 1);
        let [block, blocks, shard, k, m] = [6, 7, 8, 9, 10].map(|i| p[i] as usize);
        if length == 0 || length > MAX_FRAME { return vec![] }
        let shards = length.div_ceil(MAX_SHARD);
        let count = shards.div_ceil(MAX_DATA_SHARDS);
        if blocks != count || block >= blocks || k != shards / count + usize::from(block < shards % count)
            || k + m > fec::MAX_SHARDS || shard >= k + m || p.len() - HEADER != length.div_ceil(shards)
            || self.next.is_some_and(|n| id < n) { return vec![] }
        let f = self.pending.entry(id).or_insert_with(|| Pending { length, keyframe, blocks: (0..blocks).map(|_| None).collect() });
        if f.length != length || f.keyframe != keyframe { return vec![] }
        let b = f.blocks[block].get_or_insert_with(|| Block { shards: vec![None; k + m], received: 0, data: None });
        if b.data.is_some() || b.shards.len() != k + m || b.shards[shard].is_some() { return vec![] }
        b.shards[shard] = Some(p[HEADER..].to_vec());
        b.received += 1;
        if b.received >= k { b.data = fec::recover(std::mem::take(&mut b.shards), k) }
        let complete = f.complete();
        if self.pending.len() > MAX_PENDING { self.pending.pop_first(); }
        if complete { self.drain() } else { vec![] }
    }

    fn drain(&mut self) -> Vec<Frame> {
        let mut out = Vec::new();
        loop {
            if !self.needs_keyframe && self.next.is_some_and(|n| self.pending.get(&n).is_some_and(Pending::complete)) {
                out.push(self.take(self.next.unwrap()));
                continue
            }
            let newest = |key: bool| self.pending.iter().rev().find(|(_, f)| f.complete() && (f.keyframe || !key)).map(|(id, _)| *id);
            if let Some(id) = newest(true) { out.push(self.take(id)); self.needs_keyframe = false; continue }
            if !self.needs_keyframe && self.next.zip(newest(false)).is_some_and(|(n, c)| c >= n + PATIENCE) { self.needs_keyframe = true }
            if self.needs_keyframe { self.pending.retain(|_, f| !f.complete()) }
            return out
        }
    }

    fn take(&mut self, id: u32) -> Frame {
        let f = self.pending.remove(&id).unwrap();
        self.pending = self.pending.split_off(&id);
        self.next = Some(id + 1);
        let mut data = f.blocks.into_iter().flat_map(|b| b.unwrap().data.unwrap()).flatten().collect::<Vec<u8>>();
        data.truncate(f.length);
        Frame { id, keyframe: f.keyframe, data }
    }
}

#[cfg(test)]
mod tests {
    use crate::media::tests::vector;
    use sha2::{Digest, Sha256};

    #[test]
    fn matches_swift() {
        let frame: Vec<u8> = (0..300_001usize).map(|i| (i * 7 + (i >> 9)) as u8).collect();
        let p = super::split(&frame, 77, true, 1234, 0.1);
        assert_eq!((p.len() as u16).to_be_bytes().to_vec(), vector("video_count"));
        assert_eq!(Sha256::digest(p.concat()).to_vec(), vector("video_sha256"));
    }

    #[test]
    fn assembles_despite_loss() {
        let mut a = super::Assembler::new(super::KIND);
        let make = |id: u32, key| { let d: Vec<u8> = (0..30_000u32).map(|i| (i * 3 + id) as u8).collect(); (super::split(&d, id, key, 0, 0.2), d) };
        let (p, d) = make(0, true);
        // One in ten lost, in reverse order.
        let got: Vec<_> = p.iter().enumerate().rev().filter(|(i, _)| i % 10 != 3).flat_map(|(_, p)| a.receive(p)).collect();
        assert_eq!((got.len(), &got[0].data), (1, &d));
        // A lost frame stops everything until a keyframe.
        for id in 2..5 { for p in make(id, false).0 { assert!(a.receive(&p).is_empty()) } }
        assert!(a.needs_keyframe);
        let got: Vec<_> = make(9, true).0.iter().flat_map(|p| a.receive(p)).collect();
        assert_eq!(got.iter().map(|f| f.id).collect::<Vec<_>>(), [9]);
        assert!(!a.needs_keyframe);
        assert_eq!(make(10, false).0.iter().flat_map(|p| a.receive(p)).count(), 1);
    }
}
