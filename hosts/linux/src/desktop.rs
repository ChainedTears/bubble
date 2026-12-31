//! The GNOME desktop, as a phone sees it: a virtual monitor of the phone's
//! size, with the phone's pointer and keyboard. Uses the GPU.
use crate::{audio::{Microphone, Sound}, camera::Camera, clipboard::Clipboard, files::{Event as FileEvent, Transfers}, gamepad::Gamepads, capture::{self, Capture, Event}, display::{self, Awake, Cursor, Layout, SunshineWaits, VirtualDisplay}, keys, messages::*, shell::Shell, server::{Desktop, Key, Session}};
use std::{collections::BTreeSet, path::{Path, PathBuf}, sync::{atomic::{AtomicU64, Ordering::SeqCst}, Arc, Mutex, Weak}, thread, time::Duration};

/// Kept this long after a phone leaves, so that a dropped connection doesn't
/// close and reopen a monitor.
const LINGER: Duration = Duration::from_secs(12);

pub type OnPaired = Box<dyn Fn(Key, &str) + Send + Sync>;

pub struct Gnome {
    on_paired: OnPaired,
    inner: Arc<Mutex<Inner>>,
    extras: Mutex<Extras>,
    /// Changes whenever a phone comes or goes.
    visits: Arc<AtomicU64>,
}

/// What a phone may use besides the screen. Apart from `Inner`, whose lock can
/// be held for seconds while the screens are arranged.
#[derive(Default)]
struct Extras {
    session: Weak<Session>,
    sound: Option<Sound>,
    microphone: Option<Microphone>,
    camera: Option<Camera>,
    gamepads: Option<Gamepads>,
    files: Option<Arc<Transfers>>,
}

impl Extras {
    fn is(&self, s: &Arc<Session>) -> bool { self.session.upgrade().is_some_and(|a| Arc::ptr_eq(&a, s)) }

    /// Gives the message back if it is for the desktop.
    fn received(&mut self, s: &Arc<Session>, m: Message) -> Option<Message> {
        let failed = |what: &str| eprintln!("{what} didn't start");
        match m {
            Message::Sound { on: false } => self.sound = None,
            Message::Sound { on: true } => if self.sound.is_none() {
                let to = Arc::downgrade(s);
                self.sound = Sound::start(move |d| if let Some(s) = to.upgrade() { s.send_sound(d) });
                if self.sound.is_none() { failed("sound") }
            },
            Message::Microphone { on: false } => self.microphone = None,
            Message::Microphone { on: true } => {
                self.microphone = Microphone::start(); // also when the phone starts counting afresh
                if self.microphone.is_none() { failed("the microphone") }
            }
            Message::Camera { on: false } => self.camera = None,
            Message::Camera { on: true } => {
                let to = Arc::downgrade(s);
                self.camera = Camera::start(move || if let Some(s) = to.upgrade() { s.send(&Message::CameraKeyframe {}) });
                if self.camera.is_none() { failed("the camera") }
            }
            m => return Some(m),
        }
        None
    }
}

/// Where files from the phone go.
fn downloads() -> PathBuf {
    let home = PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
    // Without a setting it answers with the home folder itself.
    let asked = std::process::Command::new("xdg-user-dir").arg("DOWNLOAD").output().ok()
        .map(|o| PathBuf::from(String::from_utf8_lossy(&o.stdout).trim())).filter(|p| p.is_absolute() && *p != home);
    asked.unwrap_or_else(|| home.join("Downloads"))
}

#[derive(Default)]
struct Inner {
    clipboard: Option<Clipboard>,
    awake: Option<Awake>,
    /// Whoever is here now, for what outlives one connection.
    present: Arc<Mutex<Weak<Session>>>,
    capture: Option<Capture>,
    display: Option<VirtualDisplay>,
    shell: Option<Shell>,
    before: Option<Layout>,
    name: String,
    sunshine: Option<SunshineWaits>,
    session: Weak<Session>,
    codec: Option<Codec>,
    size: (f64, f64),
    scale: f64,
    at: (f64, f64),
    buttons: BTreeSet<i32>,
    keys: BTreeSet<u32>,
    game: bool,
}

impl Gnome {
    pub fn new(on_paired: OnPaired) -> Self { Self { on_paired, inner: Default::default(), extras: Default::default(), visits: Default::default() } }

    /// Who is connected.
    pub fn client(&self) -> Option<String> { self.extras.lock().unwrap().session.upgrade().filter(|s| !s.is_closed()).map(|s| s.client.clone()) }

    /// Returns what couldn't be sent.
    pub fn send_files(&self, paths: &[PathBuf]) -> Vec<String> {
        let files = self.extras.lock().unwrap().files.clone();
        let Some(files) = files else { return vec!["No iPhone is connected.".into()] };
        paths.iter().filter_map(|p: &PathBuf| files.send(Path::new(p)).err()).collect()
    }
}

impl Inner {
    fn is(&self, s: &Arc<Session>) -> bool { self.session.upgrade().is_some_and(|a| Arc::ptr_eq(&a, s)) }

    /// Also used to resize.
    fn start(&mut self, s: &Arc<Session>, r: StreamRequest) -> Result<(), String> {
        let pixels = (r.width as u32, r.height as u32);
        if self.awake.is_none() { self.awake = Awake::new().map_err(|e| eprintln!("keeping awake: {e}")).ok() }
        if self.display.is_none() {
            self.capture = None;
            self.sunshine = Some(SunshineWaits::new().ok_or("Sunshine is changing the screens. Try again in a moment.")?);
            self.before = Layout::now().map_err(|e| eprintln!("reading the screens: {e}")).ok();
            self.shell = Shell::prepare(&self.before.as_ref().map(Layout::names).unwrap_or_default());
            if self.shell.is_none() { eprintln!("Bubble's GNOME extension isn't running, so the monitor will be off meanwhile. Log out and in once to load it.") }
            let d = VirtualDisplay::new(Cursor::Metadata).map_err(|e| format!("GNOME wouldn't add a display: {e}"))?;
            let to = self.present.clone();
            self.clipboard = Clipboard::watch(d.remote(), move |m| { let s = to.lock().unwrap().upgrade(); if let Some(s) = s { s.send(&m) } })
                .map_err(|e| eprintln!("clipboard: {e}")).ok();
            self.display = Some(d);
        }
        let node = self.display.as_ref().unwrap().node;
        match &self.capture {
            Some(c) if self.codec == Some(r.codec) => {
                c.resize(pixels, r.frame_rate as u32);
                c.set_bitrate(r.bitrate);
            }
            _ => {
                self.capture = None;
                let codec = match r.codec { Codec::Hevc => capture::Codec::Hevc, Codec::H264 => capture::Codec::H264 };
                let out = Arc::downgrade(s);
                let mut missed = false;
                self.capture = Capture::start(node, pixels, r.frame_rate as u32, codec, r.bitrate, move |e| {
                    let Some(s) = out.upgrade() else { return };
                    match e {
                        Event::Frame(f) => {
                            if missed && !f.keyframe { return }
                            missed = !s.send_video(f.data.to_vec(), f.keyframe, (f.captured_ns / 1_000_000) as u32);
                        }
                        Event::Cursor(c) => if let Some(m) = cursor_message(&c) { s.send(&m) },
                        Event::Failed(m) => s.send(&Message::Problem { message: format!("Capturing the screen failed: {m}") }),
                    }
                });
                self.codec = Some(r.codec);
                if self.capture.is_none() { return Err("The screen capture didn't start.".into()) }
            }
        }
        // The monitor takes on its size once the stream has agreed to it.
        self.scale = 1.0;
        // GNOME may also rearrange things itself just after a resize, so the
        // layout has to be seen to hold.
        let mut held = 0;
        for _ in 0..60 {
            match display::take_over(pixels, r.scale, self.before.as_ref(), self.shell.is_some()) {
                Ok(Some((scale, name, already))) => {
                    self.scale = scale;
                    held = if already { held + 1 } else { 0 };
                    if held == 4 {
                        match self.shell.as_ref().map(|x| x.begin(&name)) {
                            Some(Ok(n)) => println!("showing on {n} monitor(s)"),
                            Some(Err(e)) => eprintln!("extension: {e}"),
                            None => {}
                        }
                        self.name = name;
                        break
                    }
                    thread::sleep(Duration::from_millis(50));
                }
                Ok(None) => { held = 0; thread::sleep(Duration::from_millis(50)) }
                Err(e) => { eprintln!("arranging the screens: {e}"); break }
            }
        }
        self.size = (pixels.0 as f64 / self.scale, pixels.1 as f64 / self.scale);
        self.at = (self.size.0 / 2.0, self.size.1 / 2.0);
        s.send(&Message::Started { width: r.width, height: r.height, scale: self.scale, codec: r.codec });
        self.point(s);
        if let Some(c) = &self.capture { c.request_keyframe() }
        Ok(())
    }

    /// Gives the desktop back to the computer's own screens.
    fn close(&mut self) {
        if let Some(x) = &self.shell { x.end() }
        let restore = |l: &Option<Layout>, beside: Option<&str>| if let Some(Err(e)) = l.as_ref().map(|l| l.restore(beside)) { eprintln!("restoring the screens: {e}") };
        // Windows go home while both places exist, which is gentler on GNOME.
        if self.display.is_some() { restore(&self.before, Some(&self.name)); thread::sleep(Duration::from_millis(700)); }
        self.capture = None;
        self.clipboard = None;
        self.awake = None;
        if self.display.take().is_some() {
            thread::sleep(Duration::from_millis(700));
            restore(&self.before, None); // losing a screen makes GNOME pick a layout itself
        }
        if let Some(x) = self.shell.take() { x.finish() }
        self.before = None;
        self.sunshine = None;
    }

    fn point(&self, s: &Session) {
        if let Some(d) = self.display.as_ref().filter(|_| !self.game) { let _ = d.pointer_to(self.at.0, self.at.1); }
        s.send_cursor(self.at.0, self.at.1, true);
    }

    fn play(&mut self, on: bool) {
        if self.game == on || !self.shell.as_ref().is_some_and(|x| x.pointer(on)) { return }
        self.game = on;
        println!("game mode {}", if on { "on" } else { "off" });
    }

    fn key(&mut self, code: u32, down: bool) {
        if down { self.keys.insert(code); } else if !self.keys.remove(&code) { return }
        if let Some(d) = &self.display { let _ = d.key(code, down); }
    }
    fn button(&mut self, code: i32, down: bool) {
        let changed = if down { self.buttons.insert(code) } else { self.buttons.remove(&code) };
        if !changed { return }
        if let Some(d) = &self.display { let _ = d.button(code, down); }
    }
    /// Never leave anything held down on a computer nobody is touching.
    fn release_all(&mut self) {
        for k in self.keys.clone() { self.key(k, false) }
        for b in self.buttons.clone() { self.button(b, false) }
    }
}

fn cursor_message(c: &capture::CursorImage) -> Option<Message> {
    let mut png = Vec::new();
    let mut e = png::Encoder::new(&mut png, c.width, c.height);
    e.set_color(png::ColorType::Rgba);
    e.set_depth(png::BitDepth::Eight);
    e.write_header().ok()?.write_image_data(&c.rgba).ok()?;
    // GNOME draws it at the display's scale; a cursor is about 24 points.
    let k = (c.width.max(c.height) as f64 / 24.0).round().max(1.0);
    Some(Message::CursorImage { png, width: c.width as f64 / k, height: c.height as f64 / k, hot_x: c.hot_x as f64 / k, hot_y: c.hot_y as f64 / k })
}

impl Desktop for Gnome {
    fn stop(&self) { let mut i = self.inner.lock().unwrap(); i.release_all(); i.close() }

    fn paired(&self, key: Key, name: &str) { (self.on_paired)(key, name) }

    fn began(&self, s: &Arc<Session>) {
        self.visits.fetch_add(1, SeqCst);
        let mut i = self.inner.lock().unwrap();
        i.release_all();
        i.play(false);
        i.capture = None; // it was sending to the previous phone
        i.session = Arc::downgrade(s);
        *i.present.lock().unwrap() = Arc::downgrade(s);
        println!("{} connected", s.client);
        drop(i);
        let (to, name) = (Arc::downgrade(s), s.client.clone());
        let files = Transfers::new(downloads(), move |m| if let Some(s) = to.upgrade() { s.send(m) }, move |e| match e {
            FileEvent::Received(p) => { let f = p.file_name().unwrap_or_default().to_string_lossy().into_owned(); thread::spawn({ let name = name.clone(); move || display::notify(&format!("From {name}"), &format!("{f} is in {}", p.parent().and_then(Path::file_name).unwrap_or_default().to_string_lossy())) }); }
            FileEvent::Sent(_) => {}
            FileEvent::Failed(f) => { let name = name.clone(); thread::spawn(move || display::notify("That file didn't make it", &format!("{f}, with {name}"))); }
        });
        let old = std::mem::replace(&mut *self.extras.lock().unwrap(), Extras { session: Arc::downgrade(s), files: Some(files), ..Default::default() });
        drop(old); // stopping streams takes a moment
    }

    fn ended(&self, s: &Arc<Session>) {
        let mut e = self.extras.lock().unwrap();
        let old = e.is(s).then(|| std::mem::take(&mut *e));
        drop(e);
        drop(old);
        let mut i = self.inner.lock().unwrap();
        if !i.is(s) { return }
        println!("{} left", s.client);
        i.release_all();
        i.play(false);
        i.session = Weak::new();
        drop(i);
        let visit = self.visits.fetch_add(1, SeqCst) + 1;
        let (visits, inner) = (self.visits.clone(), self.inner.clone());
        thread::spawn(move || {
            thread::sleep(LINGER);
            let mut i = inner.lock().unwrap();
            if visits.load(SeqCst) != visit { return }
            i.close();
        });
    }

    fn media(&self, s: &Arc<Session>, p: Vec<u8>) {
        let mut e = self.extras.lock().unwrap();
        if !e.is(s) { return }
        match p.first() {
            Some(&AUDIO) => if let Some(m) = &mut e.microphone { m.receive(&p) },
            Some(&GAMEPAD) => e.gamepads.get_or_insert_with(Default::default).receive(&p),
            _ => if let Some(c) = &e.camera { c.receive(p) },
        }
    }

    fn received(&self, s: &Arc<Session>, m: Message) {
        let files = { let e = self.extras.lock().unwrap(); if !e.is(s) { return } e.files.clone() };
        let Some(m) = (match files { Some(f) => f.received(m), None => Some(m) }) else { return };
        let Some(m) = self.extras.lock().unwrap().received(s, m) else { return };
        let mut i = self.inner.lock().unwrap();
        if !i.is(s) { return }
        match m {
            Message::Start { request } => match i.start(s, request.clamped()) {
                Ok(()) => {
                    let mut names = ["sound", "microphone", "camera", "gamepad", "files"].map(String::from).to_vec();
                    // An older extension stays loaded until the next login.
                    let game = i.game;
                    if i.shell.as_ref().is_some_and(|x| x.pointer(game)) { names.push("game".into()) }
                    s.send(&Message::Abilities { names });
                }
                Err(message) => { eprintln!("{message}"); s.send(&Message::Problem { message }) }
            },
            Message::Clipboard { text } => if let Some(c) = &i.clipboard { c.set_text(text) },
            Message::ClipboardImage { png } => if let Some(c) = &i.clipboard { c.set_png(png) },
            Message::Game { on } => { i.play(on); i.point(s) }
            Message::RequestKeyframe {} => if let Some(c) = &i.capture { c.request_keyframe() },
            Message::Button { button, down, .. } => {
                let code = match button { Button::Left => 0x110, Button::Right => 0x111, Button::Middle => 0x112 };
                i.button(code, down);
            }
            Message::Key { usage, down } => if let Some(code) = keys::evdev(usage) { i.key(code, down) },
            Message::Text { text } => for c in text.chars().filter(|c| !c.is_control()).take(10_000) {
                if let Some(d) = &i.display { if d.character(c).is_err() { break } }
            },
            _ => {}
        }
    }

    fn moved(&self, s: &Arc<Session>, step: Step) {
        let mut i = self.inner.lock().unwrap();
        if !i.is(s) { return }
        s.applied(step);
        if step.dx != 0.0 || step.dy != 0.0 {
            i.at.0 = (i.at.0 + step.dx).clamp(0.0, (i.size.0 - 1.0).max(0.0));
            i.at.1 = (i.at.1 + step.dy).clamp(0.0, (i.size.1 - 1.0).max(0.0));
            if i.game { if let Some(d) = &i.display { let _ = d.pointer_by(step.dx, step.dy); } }
        }
        i.point(s);
        if step.scroll_x != 0.0 || step.scroll_y != 0.0 {
            // The phone sends how far the content moves; GNOME wants how far to scroll.
            if let Some(d) = &i.display { let _ = d.scroll(-step.scroll_x, -step.scroll_y); }
        }
    }
}
