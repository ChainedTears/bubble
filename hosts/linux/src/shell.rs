//! Talks to Bubble's GNOME extension, which moves windows to the phone's
//! display and keeps the computer's monitor showing it. See extension.js.
use zbus::{blocking::{fdo::DBusProxy, Connection, Proxy}, Result};

const NAME: &str = "personal.bubble.Shell";

/// While this lives, the extension puts everything back if the host dies.
pub struct Shell(Proxy<'static>);

impl Shell {
    /// Notes where windows are; call before any screen changes. None if the
    /// extension isn't running.
    pub fn prepare(screens: &[String]) -> Option<Self> {
        let bus = Connection::session().ok()?;
        if !DBusProxy::new(&bus).ok()?.name_has_owner(NAME.try_into().ok()?).ok()? { return None }
        let p = Proxy::new_owned(bus, NAME, "/personal/bubble/Shell", NAME).ok()?;
        p.call::<_, _, ()>("Prepare", &(screens,)).map_err(|e| eprintln!("extension: {e}")).ok()?;
        Some(Self(p))
    }
    /// Returns how many monitors show the phone's display.
    pub fn begin(&self, display: &str) -> Result<i32> { self.0.call("Begin", &(display,)) }
    /// Draws the pointer into the picture and keeps it on the phone's display.
    pub fn pointer(&self, on: bool) -> bool { self.0.call::<_, _, ()>("Pointer", &(on,)).is_ok() }
    pub fn end(&self) { let _ = self.0.call::<_, _, ()>("End", &()); }
    pub fn finish(&self) { let _ = self.0.call::<_, _, ()>("Finish", &()); }
}
