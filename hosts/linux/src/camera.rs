//! The phone's camera, as one that apps here can use.
use crate::video::{Assembler, CAMERA};
use std::{ffi::c_void, sync::mpsc::{sync_channel, SyncSender}, thread, time::{Duration, Instant}};

extern "C" {
    fn bubble_camera_start(width: u32, height: u32, fps: u32) -> *mut c_void;
    fn bubble_camera_show(c: *mut c_void, data: *const u8, size: usize) -> i32;
    fn bubble_camera_stop(c: *mut c_void);
}

/// What the phone always sends.
pub const SIZE: (u32, u32) = (1280, 720);

struct Raw(*mut c_void);
// SAFETY: moved to one thread and used only there.
unsafe impl Send for Raw {}
impl Drop for Raw { fn drop(&mut self) { unsafe { bubble_camera_stop(self.0) } } }

pub struct Camera { packets: SyncSender<Vec<u8>> }

impl Camera {
    /// `keyframe` is called, not too often, when one is needed.
    pub fn start(keyframe: impl Fn() + Send + 'static) -> Option<Self> {
        // SAFETY: null is checked; Raw frees it.
        let raw = unsafe { bubble_camera_start(SIZE.0, SIZE.1, 30) };
        if raw.is_null() { return None }
        let raw = Raw(raw);
        let (packets, rx) = sync_channel::<Vec<u8>>(1024);
        // Its own thread, so that decoding never holds up the pointer.
        thread::spawn(move || {
            let raw = raw;
            let (mut a, mut asked) = (Assembler::new(CAMERA), None::<Instant>);
            for p in rx {
                for f in a.receive(&p) {
                    // SAFETY: only this thread uses it.
                    if unsafe { bubble_camera_show(raw.0, f.data.as_ptr(), f.data.len()) } == 0 { a.needs_keyframe = true }
                }
                if a.needs_keyframe && asked.is_none_or(|t| t.elapsed() > Duration::from_millis(250)) { asked = Some(Instant::now()); keyframe() }
            }
        });
        Some(Self { packets })
    }
    pub fn receive(&self, payload: Vec<u8>) { let _ = self.packets.try_send(payload); }
}
