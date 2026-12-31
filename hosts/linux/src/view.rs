//! Video to pictures, for the app. See native/view.h.
use std::ffi::{c_int, c_void};

extern "C" {
    fn bubble_view_open(hevc: c_int, software: c_int) -> *mut c_void;
    fn bubble_view_decode(v: *mut c_void, data: *const u8, size: usize, call: extern "C" fn(*mut c_void, *const u8, usize, u32, u32), user: *mut c_void) -> c_int;
    fn bubble_view_is_hardware(v: *mut c_void) -> c_int;
    fn bubble_view_close(v: *mut c_void);
}

pub struct Picture { pub pixels: Vec<u8>, pub stride: usize, pub width: u32, pub height: u32 }
pub struct View(*mut c_void);
// SAFETY: used by one thread at a time, through &mut.
unsafe impl Send for View {}

extern "C" fn picture(user: *mut c_void, pixels: *const u8, stride: usize, width: u32, height: u32) {
    // SAFETY: `user` is the Option below, and there are `stride * height` bytes.
    unsafe { *(user as *mut Option<Picture>) = Some(Picture { pixels: std::slice::from_raw_parts(pixels, stride * height as usize).to_vec(), stride, width, height }) }
}

impl View {
    /// BUBBLE_SOFTWARE=1 leaves the graphics card out of it.
    pub fn open(hevc: bool) -> Option<Self> {
        let v = unsafe { bubble_view_open(hevc as c_int, std::env::var_os("BUBBLE_SOFTWARE").is_some() as c_int) };
        (!v.is_null()).then_some(Self(v))
    }
    /// The newest picture, and whether the video is intact.
    pub fn decode(&mut self, data: &[u8]) -> (Option<Picture>, bool) {
        let mut out = None::<Picture>;
        // SAFETY: the callback runs only during the call.
        let good = unsafe { bubble_view_decode(self.0, data.as_ptr(), data.len(), picture, (&mut out as *mut Option<Picture>).cast()) } != 0;
        (out, good)
    }
    pub fn hardware(&self) -> bool { unsafe { bubble_view_is_hardware(self.0) != 0 } }
}
impl Drop for View { fn drop(&mut self) { unsafe { bubble_view_close(self.0) } } }
