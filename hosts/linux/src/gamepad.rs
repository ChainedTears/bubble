//! A gamepad on the phone, as an Xbox 360 one here, which every game knows.
use std::{fs::{File, OpenOptions}, io::{self, Write}, os::{fd::AsRawFd, unix::fs::OpenOptionsExt}, sync::{Arc, Mutex}, thread, time::{Duration, Instant}};

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct State { pub buttons: u32, pub sticks: [i16; 4], pub triggers: [u8; 2] }

const KEY: u16 = 1;
const ABS: u16 = 3;
/// In the order of GamepadState.Button; the last four are the directional pad.
const BUTTONS: [u16; 11] = [0x130, 0x131, 0x133, 0x134, 0x136, 0x137, 0x13a, 0x13b, 0x13c, 0x13d, 0x13e];
const UP: u32 = 1 << 11;
const STICKS: [u16; 4] = [0, 1, 3, 4];
const TRIGGERS: [u16; 2] = [2, 5];
const HAT: [u16; 2] = [0x10, 0x11];

/// Everything that differs, as evdev events.
fn changes(old: &State, new: &State) -> Vec<(u16, u16, i32)> {
    let mut out = Vec::new();
    for (i, code) in BUTTONS.iter().enumerate() {
        let on = |s: &State| (s.buttons >> i & 1) as i32;
        if on(old) != on(new) { out.push((KEY, *code, on(new))) }
    }
    for (i, code) in STICKS.iter().enumerate() { if old.sticks[i] != new.sticks[i] { out.push((ABS, *code, new.sticks[i] as i32)) } }
    for (i, code) in TRIGGERS.iter().enumerate() { if old.triggers[i] != new.triggers[i] { out.push((ABS, *code, new.triggers[i] as i32)) } }
    let hat = |s: &State| { let on = |n: u32| (s.buttons / UP >> n & 1) as i32; [on(3) - on(2), on(1) - on(0)] };
    for i in 0..2 { if hat(old)[i] != hat(new)[i] { out.push((ABS, HAT[i], hat(new)[i])) } }
    out
}

struct Device { file: File, state: State }

impl Device {
    fn new() -> io::Result<Self> {
        let file = OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK).open("/dev/uinput")?;
        let call = |request: u64, arg: usize| -> io::Result<()> {
            // SAFETY: every request below takes an int or a pointer to a buffer of the size in its number.
            if unsafe { libc::ioctl(file.as_raw_fd(), request as _, arg) } < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
        };
        const SET_EV: u64 = 0x4004_5564;
        const SET_KEY: u64 = 0x4004_5565;
        const ABS_SETUP: u64 = 0x401c_5504;
        const SETUP: u64 = 0x405c_5503;
        const CREATE: u64 = 0x5501;
        for e in [KEY, ABS] { call(SET_EV, e as usize)? }
        for b in BUTTONS { call(SET_KEY, b as usize)? }
        let axis = |code: u16, least: i32, most: i32, fuzz: i32, flat: i32| {
            let mut d = [0i32; 7]; // code, then value, min, max, fuzz, flat, resolution
            d[0] = code as i32;
            (d[2], d[3], d[4], d[5]) = (least, most, fuzz, flat);
            call(ABS_SETUP, d.as_ptr() as usize)
        };
        for a in STICKS { axis(a, -32768, 32767, 16, 128)? }
        for a in TRIGGERS { axis(a, 0, 255, 0, 0)? }
        for a in HAT { axis(a, -1, 1, 0, 0)? }
        let mut setup = [0u8; 92];
        for (i, v) in [3u16, 0x045e, 0x028e, 0x0114].iter().enumerate() { setup[i * 2..i * 2 + 2].copy_from_slice(&v.to_ne_bytes()) } // USB, Microsoft
        let name = b"Microsoft X-Box 360 pad";
        setup[8..8 + name.len()].copy_from_slice(name);
        call(SETUP, setup.as_ptr() as usize)?;
        call(CREATE, 0)?;
        Ok(Self { file, state: State::default() })
    }

    fn show(&mut self, s: State) {
        let mut out = Vec::new();
        let mut event = |kind: u16, code: u16, value: i32| {
            out.extend([0u8; 16]); // the kernel fills in the time
            out.extend(kind.to_ne_bytes()); out.extend(code.to_ne_bytes()); out.extend(value.to_ne_bytes());
        };
        let new = changes(&self.state, &s);
        if new.is_empty() { return }
        for (kind, code, value) in new { event(kind, code, value) }
        event(0, 0, 0);
        self.state = s;
        let _ = self.file.write_all(&out);
    }
}

#[derive(Default)]
struct Slot { device: Option<Device>, sequence: u32, heard: Option<Instant>, failed: bool }

/// Up to four. Dropping this unplugs them.
pub struct Gamepads { slots: Arc<Mutex<[Slot; 4]>> }

impl Default for Gamepads {
    fn default() -> Self {
        let slots: Arc<Mutex<[Slot; 4]>> = Default::default();
        // The phone repeats itself, so silence means it is gone: let go of
        // everything soon, and unplug later.
        let weak = Arc::downgrade(&slots);
        thread::spawn(move || while let Some(s) = weak.upgrade() {
            for slot in s.lock().unwrap().iter_mut() {
                let quiet = slot.heard.map_or(Duration::ZERO, |t| t.elapsed());
                if quiet > Duration::from_secs(20) { *slot = Slot { sequence: slot.sequence, ..Default::default() } }
                else if quiet > Duration::from_secs(1) { if let Some(d) = &mut slot.device { d.show(State::default()) } }
            }
            drop(s);
            thread::sleep(Duration::from_millis(250));
        });
        Self { slots }
    }
}

impl Gamepads {
    pub fn receive(&self, payload: &[u8]) {
        let Some((index, state, sequence)) = crate::messages::read_gamepad(payload) else { return };
        let mut all = self.slots.lock().unwrap();
        let Some(slot) = all.get_mut(index as usize) else { return };
        if sequence <= slot.sequence { return }
        slot.sequence = sequence;
        let Some(state) = state else { slot.device = None; slot.heard = None; slot.failed = false; return };
        slot.heard = Some(Instant::now());
        if slot.device.is_none() && !slot.failed {
            match Device::new() {
                Ok(d) => { println!("gamepad connected"); slot.device = Some(d) }
                Err(e) => { eprintln!("adding a gamepad: {e}"); slot.failed = true }
            }
        }
        if let Some(d) = &mut slot.device { d.show(state) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_changes_are_sent() {
        let a = State { buttons: 1 | 1 << 11 | 1 << 14, sticks: [5, 0, 0, -9], triggers: [0, 255] };
        assert_eq!(changes(&State::default(), &a), [(KEY, 0x130, 1), (ABS, 0, 5), (ABS, 4, -9), (ABS, 5, 255), (ABS, 0x10, 1), (ABS, 0x11, -1)]);
        assert!(changes(&a, &a).is_empty());
        assert_eq!(changes(&a, &State { buttons: 0, ..a }), [(KEY, 0x130, 0), (ABS, 0x10, 0), (ABS, 0x11, 0)]);
    }
}
