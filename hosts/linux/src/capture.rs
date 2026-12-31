//! Safe wrapper around `native/capture.c`.
use std::ffi::{c_char, c_int, c_void, CStr};

#[derive(Clone, Copy)]
pub enum Codec {
    Hevc = 0,
    H264 = 1,
}

#[repr(C)]
struct RawFrame {
    data: *const u8,
    size: usize,
    keyframe: bool,
    width: u32,
    height: u32,
    sequence: u64,
    captured_ns: i64,
    received_ns: i64,
    encoded_ns: i64,
}

pub struct Frame<'a> {
    pub data: &'a [u8],
    pub keyframe: bool,
    pub size: (u32, u32),
    /// Counts captured pictures; a gap means some were skipped to stay current.
    pub sequence: u64,
    pub captured_ns: i64,
    pub received_ns: i64,
    pub encoded_ns: i64,
}

#[repr(C)]
struct RawCursor { pixels: *const u8, stride: u32, width: u32, height: u32, hot_x: i32, hot_y: i32, bgra: bool }

/// The pointer's picture: RGBA, not premultiplied, ready for a PNG.
pub struct CursorImage { pub rgba: Vec<u8>, pub width: u32, pub height: u32, pub hot_x: i32, pub hot_y: i32 }

pub enum Event<'a> {
    Cursor(CursorImage),
    Frame(Frame<'a>),
    /// The capture has failed and will send nothing more.
    Failed(String),
}

type Handler = Box<dyn FnMut(Event) + Send>;

extern "C" {
    fn bubble_capture_start(
        node: u32, width: u32, height: u32, fps: u32, codec: c_int, bitrate: i64,
        on_frame: extern "C" fn(*mut c_void, *const RawFrame),
        on_error: extern "C" fn(*mut c_void, *const c_char),
        on_cursor: extern "C" fn(*mut c_void, *const RawCursor), user: *mut c_void,
    ) -> *mut c_void;
    fn bubble_capture_resize(c: *mut c_void, width: u32, height: u32, fps: u32);
    fn bubble_capture_set_bitrate(c: *mut c_void, bitrate: i64);
    fn bubble_capture_request_keyframe(c: *mut c_void);
    fn bubble_capture_stop(c: *mut c_void);
}

extern "C" fn on_frame(user: *mut c_void, f: *const RawFrame) {
    // SAFETY: `user` is the boxed handler, alive until after stop(); the C side
    // calls it from one thread at a time and `f` is valid for this call.
    let (handler, f) = unsafe { (&mut *(user as *mut Handler), &*f) };
    let data = unsafe { std::slice::from_raw_parts(f.data, f.size) };
    handler(Event::Frame(Frame {
        data, keyframe: f.keyframe, size: (f.width, f.height), sequence: f.sequence,
        captured_ns: f.captured_ns, received_ns: f.received_ns, encoded_ns: f.encoded_ns,
    }));
}

extern "C" fn on_error(user: *mut c_void, message: *const c_char) {
    // SAFETY: as above; `message` is NUL-terminated.
    let (handler, m) = unsafe { (&mut *(user as *mut Handler), CStr::from_ptr(message)) };
    handler(Event::Failed(m.to_string_lossy().into_owned()));
}

extern "C" fn on_cursor(user: *mut c_void, c: *const RawCursor) {
    // SAFETY: as above; the C side has checked that every row is in bounds.
    let (handler, c) = unsafe { (&mut *(user as *mut Handler), &*c) };
    let mut rgba = Vec::with_capacity((c.width * c.height * 4) as usize);
    for y in 0..c.height as usize {
        let row = unsafe { std::slice::from_raw_parts(c.pixels.add(y * c.stride as usize), c.width as usize * 4) };
        for p in row.chunks_exact(4) {
            let (r, g, b, a) = if c.bgra { (p[2], p[1], p[0], p[3]) } else { (p[0], p[1], p[2], p[3]) };
            let whole = |v: u8| if a == 0 { 0 } else { (v as u32 * 255 / a as u32).min(255) as u8 };
            rgba.extend([whole(r), whole(g), whole(b), a]);
        }
    }
    handler(Event::Cursor(CursorImage { rgba, width: c.width, height: c.height, hot_x: c.hot_x, hot_y: c.hot_y }));
}

pub struct Capture {
    raw: *mut c_void,
    handler: *mut Handler,
}

// SAFETY: every C entry point takes the loop lock or touches an atomic.
unsafe impl Send for Capture {}

impl Capture {
    /// Returns None on failure, after the handler has been given the reason.
    pub fn start(
        node: u32, (width, height): (u32, u32), fps: u32, codec: Codec, bitrate: i64,
        handler: impl FnMut(Event) + Send + 'static,
    ) -> Option<Self> {
        let handler: *mut Handler = Box::into_raw(Box::new(Box::new(handler)));
        // SAFETY: the handler outlives the capture (freed below or in Drop).
        let raw = unsafe {
            bubble_capture_start(node, width, height, fps, codec as c_int, bitrate, on_frame, on_error, on_cursor, handler.cast())
        };
        if raw.is_null() {
            drop(unsafe { Box::from_raw(handler) });
            return None;
        }
        Some(Self { raw, handler })
    }

    pub fn resize(&self, (width, height): (u32, u32), fps: u32) {
        unsafe { bubble_capture_resize(self.raw, width, height, fps) }
    }
    pub fn set_bitrate(&self, bitrate: i64) {
        unsafe { bubble_capture_set_bitrate(self.raw, bitrate) }
    }
    pub fn request_keyframe(&self) {
        unsafe { bubble_capture_request_keyframe(self.raw) }
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        unsafe {
            bubble_capture_stop(self.raw);
            drop(Box::from_raw(self.handler));
        }
    }
}
