//! A virtual monitor on the running GNOME session, through Mutter's D-Bus API.
//! It exists only while its stream is consumed, and disappears with this object.
use std::{collections::HashMap, time::Duration};
use zbus::{blocking::{Connection, Proxy}, zvariant::{OwnedObjectPath, OwnedValue, Value}, Result};

const CAST: &str = "org.gnome.Mutter.ScreenCast";
const REMOTE: &str = "org.gnome.Mutter.RemoteDesktop";

#[derive(Clone, Copy)]
pub enum Cursor {
    Embedded = 1,
    /// Position and image arrive beside the video, so the client can draw it.
    Metadata = 2,
}

/// Starts a stream and waits for its PipeWire node.
fn node(stream: Proxy<'static>, start: impl FnOnce() -> Result<()>) -> Result<u32> {
    let mut added = stream.receive_signal("PipeWireStreamAdded")?;
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || if let Some(m) = added.next() { let _ = tx.send(m.body().deserialize::<u32>()); });
    start()?;
    rx.recv_timeout(Duration::from_secs(5)).map_err(|_| zbus::Error::Failure("Mutter did not start the stream".into()))?
}

pub struct VirtualDisplay {
    remote: Proxy<'static>,
    stream: OwnedObjectPath,
    pub node: u32,
}

impl VirtualDisplay {
    pub fn new(cursor: Cursor) -> Result<Self> {
        let bus = Connection::session()?;
        let root = Proxy::new(&bus, REMOTE, "/org/gnome/Mutter/RemoteDesktop", REMOTE)?;
        let path: OwnedObjectPath = root.call("CreateSession", &())?;
        let remote = Proxy::new_owned(bus.clone(), REMOTE, path, format!("{REMOTE}.Session"))?;
        let id: String = remote.get_property("SessionId")?;

        let root = Proxy::new(&bus, CAST, "/org/gnome/Mutter/ScreenCast", CAST)?;
        let props = HashMap::from([("remote-desktop-session-id", Value::from(id))]);
        let path: OwnedObjectPath = root.call("CreateSession", &(props,))?;
        let cast = Proxy::new(&bus, CAST, path, format!("{CAST}.Session"))?;
        let props = HashMap::from([("cursor-mode", Value::from(cursor as u32))]);
        let stream: OwnedObjectPath = cast.call("RecordVirtual", &(props,))?;

        let proxy = Proxy::new_owned(bus.clone(), CAST, stream.clone(), format!("{CAST}.Stream"))?;
        let node = node(proxy, || remote.call("Start", &()))?;
        Ok(Self { remote, stream, node })
    }

    pub fn remote(&self) -> Proxy<'static> { self.remote.clone() }

    pub fn button(&self, code: i32, down: bool) -> Result<()> {
        self.remote.call_noreply("NotifyPointerButton", &(code, down))
    }
    /// In logical pixels; positive is down and right.
    pub fn scroll(&self, dx: f64, dy: f64) -> Result<()> {
        const FINGER: u32 = 1 << 2;
        self.remote.call_noreply("NotifyPointerAxis", &(dx, dy, FINGER))
    }
    pub fn key(&self, evdev: u32, down: bool) -> Result<()> {
        self.remote.call_noreply("NotifyKeyboardKeycode", &(evdev, down))
    }
    /// Types a character that may have no key of its own.
    pub fn character(&self, c: char) -> Result<()> {
        let sym = match c as u32 { v @ (0x20..=0x7E | 0xA0..=0xFF) => v, v => 0x0100_0000 | v };
        for down in [true, false] { self.remote.call::<_, _, ()>("NotifyKeyboardKeysym", &(sym, down))? }
        Ok(())
    }

    /// Moves the pointer by a distance, which is what games that turn with it need.
    pub fn pointer_by(&self, dx: f64, dy: f64) -> Result<()> {
        self.remote.call_noreply("NotifyPointerMotionRelative", &(dx, dy))
    }

    /// Moves the pointer to a position in this display's logical coordinates.
    pub fn pointer_to(&self, x: f64, y: f64) -> Result<()> {
        self.remote.call_noreply("NotifyPointerMotionAbsolute", &(self.stream.as_str(), x, y))
    }
}

impl Drop for VirtualDisplay {
    fn drop(&mut self) {
        let _ = self.remote.call::<_, _, ()>("Stop", &());
    }
}

/// Wakes the screens, and keeps them and the computer awake while it lives.
pub struct Awake(Proxy<'static>, u32);

impl Awake {
    pub fn new() -> Result<Self> {
        config()?.set_property("PowerSaveMode", 0i32).map_err(zbus::Error::from)?;
        let m = "org.gnome.SessionManager";
        let p = Proxy::new_owned(Connection::session()?, m, "/org/gnome/SessionManager", m)?;
        const SLEEP: u32 = 4;
        const IDLE: u32 = 8;
        let cookie = p.call("Inhibit", &("bubble", 0u32, "An iPhone is using this computer", SLEEP | IDLE))?;
        Ok(Self(p, cookie))
    }
}
impl Drop for Awake { fn drop(&mut self) { let _ = self.0.call::<_, _, ()>("Uninhibit", &(self.1,)); } }

/// A notification on the computer.
pub fn notify(title: &str, text: &str) {
    let n = "org.freedesktop.Notifications";
    let _ = Connection::session().and_then(|c| Proxy::new(&c, n, "/org/freedesktop/Notifications", n)?.call::<_, _, u32>("Notify",
        &("Bubble", 0u32, "phone", title, text, Vec::<&str>::new(), HashMap::<&str, Value>::new(), 6000i32)));
}

type MonitorId = (String, String, String, String);
type Mode = (String, i32, i32, f64, f64, Vec<f64>, HashMap<String, OwnedValue>);
type Monitor = (MonitorId, Vec<Mode>, HashMap<String, OwnedValue>);
type Logical = (i32, i32, f64, u32, bool, Vec<MonitorId>, HashMap<String, OwnedValue>);
type State = (u32, Vec<Monitor>, Vec<Logical>, HashMap<String, OwnedValue>);
type NewMonitor = (String, String, HashMap<String, Value<'static>>);
type NewLogical = (i32, i32, f64, u32, bool, Vec<NewMonitor>);

const CONFIG: &str = "org.gnome.Mutter.DisplayConfig";
const TEMPORARY: u32 = 1; // GNOME never writes it to disk

fn config() -> Result<Proxy<'static>> {
    Proxy::new_owned(Connection::session()?, CONFIG, "/org/gnome/Mutter/DisplayConfig", CONFIG)
}
fn flag(m: &HashMap<String, OwnedValue>, name: &str) -> bool { m.get(name).is_some_and(|v| matches!(**v, Value::Bool(true))) }
fn current(m: &Monitor) -> Option<&Mode> { m.1.iter().find(|x| flag(&x.6, "is-current")) }

fn apply(c: &Proxy, serial: u32, layout: &[NewLogical]) -> Result<()> {
    c.call("ApplyMonitorsConfig", &(serial, TEMPORARY, layout, HashMap::<String, Value>::new()))
}

/// How the screens were before a phone came, to put them back afterwards.
#[derive(Clone)]
pub struct Layout(Vec<NewLogical>);

impl Layout {
    pub fn now() -> Result<Self> {
        let (_, monitors, logical, _): State = config()?.call("GetCurrentState", &())?;
        Ok(Self(logical.iter().filter_map(|l| {
            let on: Vec<NewMonitor> = l.5.iter().filter_map(|id| {
                let m = monitors.iter().find(|m| m.0 == *id)?;
                let color = m.2.get("color-mode").and_then(|v| u32::try_from(&**v).ok()).map(|v| ("color-mode".into(), Value::from(v)));
                Some((id.0.clone(), current(m)?.0.clone(), color.into_iter().collect()))
            }).collect();
            (!on.is_empty()).then_some((l.0, l.1, l.2, l.3, l.4, on))
        }).collect()))
    }

    pub fn names(&self) -> Vec<String> { self.0.iter().flat_map(|l| l.5.iter().map(|n| n.0.clone())).collect() }

    /// Goes back to it, if every one of its screens is still there. `beside`
    /// is Bubble's display while it exists: GNOME 48 crashes if a display whose
    /// stream is still open is left out of the layout.
    pub fn restore(&self, beside: Option<&str>) -> Result<()> {
        let c = config()?;
        let (serial, monitors, ..): State = c.call("GetCurrentState", &())?;
        let width = |l: &NewLogical| l.5.first().and_then(|n| monitors.iter().find(|m| m.0.0 == n.0)?.1.iter().find(|x| x.0 == n.1))
            .map_or(0, |x| ((if l.3 % 2 == 1 { x.2 } else { x.1 }) as f64 / l.2).round() as i32);
        let there = |n: &NewMonitor| monitors.iter().any(|m| m.0.0 == n.0 && m.1.iter().any(|x| x.0 == n.1));
        if self.0.is_empty() || !self.0.iter().all(|l| l.5.iter().all(there)) { return Ok(()) }
        let mut all = self.0.clone();
        if let Some(name) = beside {
            let Some(mode) = monitors.iter().find(|m| m.0.0 == name).and_then(current) else { return Ok(()) };
            let right = self.0.iter().map(|l| l.0 + width(l)).max().unwrap_or(0);
            all.push((right, 0, 1.0, 0, false, vec![(name.into(), mode.0.clone(), HashMap::new())]));
        }
        apply(&c, serial, &all)
    }
}

/// Makes Bubble's display the main one, at the closest scale GNOME offers. If
/// `keep`, the computer's own monitor stays on beside it (Bubble's extension
/// covers it); otherwise Bubble's display is the only one, because windows
/// would be left behind on the monitor. Returns the scale, the display's name,
/// and whether it was all so already; or None if it isn't there (yet).
pub fn take_over(size: (u32, u32), wanted: f64, before: Option<&Layout>, keep: bool) -> Result<Option<(f64, String, bool)>> {
    let c = config()?;
    let (serial, monitors, logical, _): State = c.call("GetCurrentState", &())?;
    let known = |name: &str| before.and_then(|b| b.0.iter().find(|l| l.5.iter().any(|n| n.0 == name)));
    let Some((ours, mode)) = monitors.iter().filter(|m| m.0.1 == "MetaVendor" && known(&m.0.0).is_none())
        .filter_map(|m| Some((m, current(m)?))).find(|(_, c)| (c.1 as u32, c.2 as u32) == size) else { return Ok(None) };
    let scale = mode.5.iter().copied().min_by(|a, b| (a - wanted).abs().total_cmp(&(b - wanted).abs())).unwrap_or(1.0);
    let mut layout: Vec<NewLogical> = vec![(0, 0, scale, 0, true, vec![(ours.0.0.clone(), mode.0.clone(), HashMap::new())])];
    // Sunshine's screen looks real to GNOME, but nobody can see it.
    let real = monitors.iter().filter(|m| m.0.0 != ours.0.0 && m.0.2 != "Sunshine VD" && (m.0.1 != "MetaVendor" || known(&m.0.0).is_some()));
    if let Some(m) = real.max_by_key(|m| known(&m.0.0).is_some()).filter(|_| keep) {
        let x = (mode.1 as f64 / scale).round() as i32;
        if let Some(l) = known(&m.0.0) {
            layout.push((x, 0, l.2, l.3, false, l.5.iter().filter(|n| n.0 == m.0.0).cloned().collect()));
        } else if let Some(best) = m.1.iter().find(|x| flag(&x.6, "is-preferred")).or(m.1.first()) {
            layout.push((x, 0, best.4, 0, false, vec![(m.0.0.clone(), best.0.clone(), HashMap::new())]));
        }
    }
    let same = layout.len() == logical.len() && layout.iter().all(|n| logical.iter().any(|l|
        (l.0, l.1, l.4) == (n.0, n.1, n.4) && (l.2 - n.2).abs() < 0.01 && l.5.first().is_some_and(|id| id.0 == n.5[0].0)));
    if !same { apply(&c, serial, &layout)? }
    Ok(Some((scale, ours.0.0.clone(), same)))
}

/// Keeps Sunshine's display helper from rearranging the screens meanwhile,
/// which would leave Bubble's display out and crash GNOME (see `restore`). It
/// waits for this lock, and carries on when it is dropped.
pub struct SunshineWaits { _lock: Option<std::fs::File> }

impl SunshineWaits {
    /// None if the helper is busy with the screens right now.
    pub fn new() -> Option<Self> {
        use std::os::fd::AsRawFd;
        let folder = std::path::PathBuf::from(std::env::var_os("XDG_RUNTIME_DIR")?).join("sunshine-vdisplay");
        if !folder.is_dir() { return Some(Self { _lock: None }) }
        let f = std::fs::OpenOptions::new().write(true).create(true).truncate(false).open(folder.join("lock")).ok()?;
        for _ in 0..60 {
            // SAFETY: the descriptor is open for as long as `f` lives.
            if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 { return Some(Self { _lock: Some(f) }) }
            std::thread::sleep(Duration::from_millis(50));
        }
        None
    }
}
