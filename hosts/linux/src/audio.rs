//! Sound as Opus, 10 ms at a time at 48 kHz. Mirrors Audio.swift.
use std::{collections::VecDeque, ffi::{c_int, c_void}, ptr, sync::{Arc, Mutex}, time::{Duration, Instant}};

pub const FRAME: usize = 480;
const LONGEST: u32 = 10;

/// Puts frames in order. A frame lost on its own comes from the next packet;
/// after a longer gap None stands for each one missing.
#[derive(Default)]
pub struct Order { next: Option<u32> }

impl Order {
    pub fn receive(&mut self, p: &[u8]) -> Vec<Option<Vec<u8>>> {
        let Some((now, before, seq)) = crate::messages::read_audio(p) else { return vec![] };
        let next = self.next.unwrap_or(seq);
        if seq < next { return vec![] }
        self.next = Some(seq.wrapping_add(1));
        let missed = seq - next;
        let mut out = Vec::new();
        if (1..=LONGEST).contains(&missed) {
            out.resize(missed as usize - 1, None);
            out.push((!before.is_empty()).then(|| before.to_vec()));
        }
        out.push(Some(now.to_vec()));
        out
    }
}

/// Holds just enough sound to cover the network's unevenness.
pub struct Playout { channels: usize, samples: VecDeque<f32>, playing: bool, target: usize, smooth: usize, dry: Option<Instant> }

const LEAST: usize = 30 * 48;

impl Default for Playout {
    fn default() -> Self { Self::new(1) }
}

impl Playout {
    pub fn new(channels: usize) -> Self { Self { channels, samples: VecDeque::new(), playing: false, target: LEAST * channels, smooth: 0, dry: None } }

    pub fn write(&mut self, new: &[f32]) {
        // Sound resuming soon after running dry was a hiccup, not silence.
        if !self.playing && self.samples.is_empty() && self.dry.take().is_some_and(|t| t.elapsed() < Duration::from_millis(200)) {
            self.target = (self.target + 480 * self.channels).min(5760 * self.channels);
        }
        self.samples.extend(new);
        if self.samples.len() > self.target + 3840 * self.channels { self.samples.drain(..self.samples.len() - self.target); }
    }

    pub fn read(&mut self, out: &mut [f32]) {
        if !self.playing && self.samples.len() >= self.target { self.playing = true }
        if !self.playing { return out.fill(0.0) }
        let n = out.len().min(self.samples.len());
        for (o, s) in out.iter_mut().zip(self.samples.drain(..n)) { *o = s }
        out[n..].fill(0.0);
        self.smooth += out.len();
        if n < out.len() { self.playing = false; self.smooth = 0; self.dry = Some(Instant::now()) }
        if self.smooth > 48000 * 20 * self.channels { self.smooth = 0; self.target = (LEAST * self.channels).max(self.target - 240 * self.channels) }
    }
}

extern "C" {
    fn opus_encoder_create(rate: i32, channels: c_int, application: c_int, error: *mut c_int) -> *mut c_void;
    fn opus_encoder_ctl(e: *mut c_void, request: c_int, ...) -> c_int;
    fn opus_encode_float(e: *mut c_void, pcm: *const f32, frames: c_int, out: *mut u8, size: i32) -> i32;
    fn opus_encoder_destroy(e: *mut c_void);
    fn opus_decoder_create(rate: i32, channels: c_int, error: *mut c_int) -> *mut c_void;
    fn opus_decode_float(d: *mut c_void, data: *const u8, size: i32, pcm: *mut f32, frames: c_int, fec: c_int) -> c_int;
    fn opus_decoder_destroy(d: *mut c_void);

    fn bubble_sound_start(heard: extern "C" fn(*mut c_void, *mut f32, u32), user: *mut c_void) -> *mut c_void;
    fn bubble_microphone_start(fill: extern "C" fn(*mut c_void, *mut f32, u32), user: *mut c_void) -> *mut c_void;
    fn bubble_speaker_start(fill: extern "C" fn(*mut c_void, *mut f32, u32), user: *mut c_void) -> *mut c_void;
    fn bubble_recorder_start(heard: extern "C" fn(*mut c_void, *mut f32, u32), user: *mut c_void) -> *mut c_void;
    fn bubble_audio_stop(a: *mut c_void);
}

pub struct Encoder { raw: *mut c_void, channels: usize }
// SAFETY: used by one thread at a time, through &mut.
unsafe impl Send for Encoder {}

impl Encoder {
    pub fn new(channels: usize, bitrate: i32) -> Option<Self> {
        const LOW_DELAY: c_int = 2051;
        const SET_BITRATE: c_int = 4002;
        // SAFETY: plain calls; null is checked.
        let raw = unsafe { opus_encoder_create(48000, channels as c_int, LOW_DELAY, ptr::null_mut()) };
        if raw.is_null() { return None }
        unsafe { opus_encoder_ctl(raw, SET_BITRATE, bitrate) };
        Some(Self { raw, channels })
    }
    /// Exactly one frame of interleaved samples.
    pub fn encode(&mut self, pcm: &[f32]) -> Option<Vec<u8>> {
        assert_eq!(pcm.len(), FRAME * self.channels);
        let mut out = vec![0; 600];
        // SAFETY: lengths match the buffers.
        let n = unsafe { opus_encode_float(self.raw, pcm.as_ptr(), FRAME as c_int, out.as_mut_ptr(), out.len() as i32) };
        if n <= 0 { return None }
        out.truncate(n as usize);
        Some(out)
    }
}
impl Drop for Encoder { fn drop(&mut self) { unsafe { opus_encoder_destroy(self.raw) } } }

pub struct Decoder { raw: *mut c_void, channels: usize }
// SAFETY: as above.
unsafe impl Send for Decoder {}

impl Decoder {
    pub fn new(channels: usize) -> Option<Self> {
        let raw = unsafe { opus_decoder_create(48000, channels as c_int, ptr::null_mut()) };
        (!raw.is_null()).then_some(Self { raw, channels })
    }
    /// For a lost frame Opus makes something up from the ones before.
    pub fn decode(&mut self, opus: Option<&[u8]>) -> Vec<f32> {
        let most = if opus.is_some() { 5760 } else { FRAME };
        let mut out = vec![0.0; most * self.channels];
        let (data, size) = opus.map_or((ptr::null(), 0), |d| (d.as_ptr(), d.len() as i32));
        // SAFETY: lengths match the buffers; null data means "lost".
        let n = unsafe { opus_decode_float(self.raw, data, size, out.as_mut_ptr(), most as c_int, 0) };
        out.truncate(n.max(0) as usize * self.channels);
        out
    }
}
impl Drop for Decoder { fn drop(&mut self) { unsafe { opus_decoder_destroy(self.raw) } } }

struct Hearing { channels: usize, encoder: Encoder, waiting: Vec<f32>, silent: usize, send: Box<dyn FnMut(Vec<u8>) + Send> }

/// What the computer is playing, as Opus frames, while this lives.
pub struct Sound { raw: *mut c_void, user: *mut Hearing }
// SAFETY: stop() joins the only other thread.
unsafe impl Send for Sound {}

extern "C" fn heard(user: *mut c_void, samples: *mut f32, frames: u32) {
    // SAFETY: `user` lives until after stop(), and this is its only user.
    let (h, new) = unsafe { (&mut *(user as *mut Hearing), std::slice::from_raw_parts(samples, frames as usize * (*(user as *mut Hearing)).channels)) };
    h.waiting.extend(new);
    while h.waiting.len() >= FRAME * h.channels {
        let frame: Vec<f32> = h.waiting.drain(..FRAME * h.channels).collect();
        // Nothing is sent for silence, after a second of it.
        h.silent = if frame.iter().all(|s| s.abs() < 1e-5) { h.silent + 1 } else { 0 };
        if h.silent > 100 { continue }
        if let Some(d) = h.encoder.encode(&frame) { (h.send)(d) }
    }
}

impl Sound {
    pub fn start(send: impl FnMut(Vec<u8>) + Send + 'static) -> Option<Self> { Self::from(false, send) }
    /// The microphone instead.
    pub fn record(send: impl FnMut(Vec<u8>) + Send + 'static) -> Option<Self> { Self::from(true, send) }
    fn from(microphone: bool, send: impl FnMut(Vec<u8>) + Send + 'static) -> Option<Self> {
        let channels = if microphone { 1 } else { 2 };
        let user = Box::into_raw(Box::new(Hearing { channels, encoder: Encoder::new(channels, 64_000 * channels as i32)?, waiting: vec![], silent: 0, send: Box::new(send) }));
        // SAFETY: freed only once the stream has stopped, or never started.
        let raw = unsafe { if microphone { bubble_recorder_start(heard, user.cast()) } else { bubble_sound_start(heard, user.cast()) } };
        if raw.is_null() { drop(unsafe { Box::from_raw(user) }); return None }
        Some(Self { raw, user })
    }
}
impl Drop for Sound {
    fn drop(&mut self) { unsafe { bubble_audio_stop(self.raw); drop(Box::from_raw(self.user)) } }
}

/// The phone's microphone, as one that apps here can use, while this lives.
pub struct Microphone { raw: *mut c_void, user: *const Mutex<Playout>, playout: Arc<Mutex<Playout>>, order: Order, decoder: Decoder }
// SAFETY: as above.
unsafe impl Send for Microphone {}

extern "C" fn fill(user: *mut c_void, samples: *mut f32, frames: u32) {
    // SAFETY: `user` lives until after stop().
    let (p, out) = unsafe { (&*(user as *const Mutex<Playout>), std::slice::from_raw_parts_mut(samples, frames as usize)) };
    p.lock().unwrap().read(out);
}

impl Microphone {
    pub fn start() -> Option<Self> {
        let decoder = Decoder::new(1)?;
        let playout = Arc::new(Mutex::new(Playout::default()));
        let user = Arc::into_raw(playout.clone());
        // SAFETY: the count taken by into_raw is given back in Drop or here.
        let raw = unsafe { bubble_microphone_start(fill, user as *mut c_void) };
        if raw.is_null() { drop(unsafe { Arc::from_raw(user) }); return None }
        Some(Self { raw, user, playout, order: Order::default(), decoder })
    }
    pub fn receive(&mut self, payload: &[u8]) {
        for f in self.order.receive(payload) {
            let pcm = self.decoder.decode(f.as_deref());
            self.playout.lock().unwrap().write(&pcm);
        }
    }
}
impl Drop for Microphone {
    fn drop(&mut self) { unsafe { bubble_audio_stop(self.raw); drop(Arc::from_raw(self.user)) } }
}

/// Plays another computer's sound here, while this lives.
pub struct Speaker { raw: *mut c_void, user: *const Mutex<Playout>, playout: Arc<Mutex<Playout>>, decoder: Decoder }
// SAFETY: as for Microphone.
unsafe impl Send for Speaker {}

extern "C" fn fill_both(user: *mut c_void, samples: *mut f32, frames: u32) {
    // SAFETY: `user` lives until after stop().
    let (p, out) = unsafe { (&*(user as *const Mutex<Playout>), std::slice::from_raw_parts_mut(samples, frames as usize * 2)) };
    p.lock().unwrap().read(out);
}

impl Speaker {
    pub fn start() -> Option<Self> {
        let (playout, decoder) = (Arc::new(Mutex::new(Playout::new(2))), Decoder::new(2)?);
        let user = Arc::into_raw(playout.clone());
        let raw = unsafe { bubble_speaker_start(fill_both, user as *mut c_void) };
        if raw.is_null() { drop(unsafe { Arc::from_raw(user) }); return None }
        Some(Self { raw, user, playout, decoder })
    }
    pub fn play(&mut self, opus: Option<&[u8]>) { let pcm = self.decoder.decode(opus); self.playout.lock().unwrap().write(&pcm) }
}
impl Drop for Speaker {
    fn drop(&mut self) { unsafe { bubble_audio_stop(self.raw); drop(Arc::from_raw(self.user)) } }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::messages::audio;

    #[test]
    fn loss_is_repaired() {
        let p: Vec<_> = (0..40u8).map(|i| audio(&[i], if i == 0 { &[] } else { std::slice::from_ref(&[0u8, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39][i as usize - 1]) }, i as u32)).collect();
        let mut o = Order::default();
        assert_eq!(o.receive(&p[0]), [Some(vec![0])]);
        assert_eq!(o.receive(&p[2]), [Some(vec![1]), Some(vec![2])]);
        assert!(o.receive(&p[1]).is_empty());
        assert_eq!(o.receive(&p[5]), [None, Some(vec![4]), Some(vec![5])]);
        assert_eq!(o.receive(&p[39]), [Some(vec![39])]);
    }

    #[test]
    fn opus_keeps_the_tone() {
        let (mut e, mut d) = (Encoder::new(1, 64000).unwrap(), Decoder::new(1).unwrap());
        let tone: Vec<f32> = (0..48000).map(|i| 0.5 * (i as f32 * std::f32::consts::TAU * 440.0 / 48000.0).sin()).collect();
        let out: Vec<f32> = tone.chunks(FRAME).flat_map(|c| { let p = e.encode(c).unwrap(); d.decode(Some(&p)) }).collect();
        assert_eq!(out.len(), 48000);
        let mid = &out[20000..40000];
        let rms = (mid.iter().map(|v| v * v).sum::<f32>() / mid.len() as f32).sqrt();
        assert!((rms - 0.3535).abs() < 0.03, "{rms}");
        assert_eq!(d.decode(None).len(), FRAME);
    }

    #[test]
    fn playout_waits_plays_and_limits() {
        let mut p = Playout::default();
        let (chunk, mut out) = ([1.0f32; 480], [9.0f32; 480]);
        let mut sum = |p: &mut Playout| { p.read(&mut out); out.iter().sum::<f32>() };
        p.write(&chunk); p.write(&chunk);
        assert_eq!(sum(&mut p), 0.0);
        p.write(&chunk);
        for _ in 0..3 { assert_eq!(sum(&mut p), 480.0) }
        assert_eq!(sum(&mut p), 0.0);
        for _ in 0..60 { p.write(&chunk) }
        assert!(p.samples.len() <= 5760 + 480);
    }
}
