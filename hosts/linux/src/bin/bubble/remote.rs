//! Another computer in a window. Mirrors RemoteWindow.swift.
use crate::{draw, me};
use bubble_host::{audio::{Sound, Speaker}, client::{Client, Computer, CursorAt, Event}, files::{self, Transfers}, keys, messages::*, view::View};
use gtk::{gdk, gio, glib, prelude::*};
use std::{cell::{Cell, RefCell}, collections::HashSet, path::PathBuf, rc::Rc, sync::{atomic::{AtomicU64, Ordering::SeqCst}, Arc, Mutex}, thread, time::{Duration, Instant}};

#[derive(Clone, PartialEq)]
enum Phase { Connecting, Live, Reconnecting, Failed(String) }

enum News { Up(Arc<Client>), Down, Message(Message), Cursor(CursorAt), Picture(gdk::Texture), File(files::Event) }

pub struct Remote {
    computer: Computer,
    pub window: gtk::Window,
    picture: gtk::Picture,
    cover: gtk::DrawingArea,
    words: gtk::Box,
    said: gtk::Label,
    again: gtk::Button,
    tools: gtk::Box,
    news: gtk::Label,
    phase: RefCell<Phase>,
    since: Cell<Instant>,
    client: RefCell<Option<Arc<Client>>>,
    generation: Cell<u32>,
    desktop: Cell<(f64, f64)>,
    host: Cell<Option<CursorAt>>,
    asked: RefCell<Option<StreamRequest>>,
    held: RefCell<HashSet<u16>>,
    buttons: RefCell<Vec<Button>>,
    clicks: Cell<(u32, Option<Instant>, i64)>,
    speaker: Arc<Mutex<Option<Speaker>>>,
    recorder: RefCell<Option<Sound>>,
    files: RefCell<Option<Arc<Transfers>>>,
    copied: RefCell<Option<String>>,
    tell: async_channel::Sender<(u32, News)>,
    pub shown: Arc<AtomicU64>,
    closed: Cell<bool>,
}

impl Remote {
    pub fn open(app: &gtk::Application, computer: &Computer, gone: impl Fn() + 'static) -> Rc<Self> {
        let (tell, hear) = async_channel::unbounded();
        let window = gtk::Window::builder().application(app).title(&computer.name).default_width(1280).default_height(800).build();
        window.add_css_class("remote");
        let bar = gtk::HeaderBar::new();
        let tools = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        let news = gtk::Label::builder().ellipsize(gtk::pango::EllipsizeMode::Middle).max_width_chars(32).css_classes(["mute"]).build();
        bar.pack_end(&tools);
        window.set_titlebar(Some(&bar));
        let picture = gtk::Picture::builder().content_fit(gtk::ContentFit::Contain).can_shrink(true).hexpand(true).vexpand(true).focusable(true).build();
        let cover = gtk::DrawingArea::builder().hexpand(true).vexpand(true).can_target(false).build();
        let words = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(8).halign(gtk::Align::Center).valign(gtk::Align::Center).margin_top(190).build();
        words.append(&gtk::Label::builder().label(&computer.name).css_classes(["name"]).build());
        let said = gtk::Label::builder().css_classes(["mute"]).build();
        words.append(&said);
        let again = gtk::Button::builder().label("Try again").css_classes(["solid"]).halign(gtk::Align::Center).visible(false).build();
        words.append(&again);
        let over = gtk::Overlay::builder().child(&picture).build();
        over.add_overlay(&cover);
        over.add_overlay(&words);
        window.set_child(Some(&over));
        let me = Rc::new(Self {
            computer: computer.clone(), window, picture, cover, words, said, again, tools, news, phase: RefCell::new(Phase::Connecting), since: Cell::new(Instant::now()),
            client: Default::default(), generation: Cell::new(0), desktop: Cell::new((0.0, 0.0)), host: Default::default(), asked: Default::default(), held: Default::default(),
            buttons: Default::default(), clicks: Cell::new((0, None, 0)), speaker: Default::default(), recorder: Default::default(), files: Default::default(), copied: Default::default(),
            tell, shown: Default::default(), closed: Cell::new(false),
        });
        me.draw_cover();
        me.make_tools();
        me.listen();
        let weak = Rc::downgrade(&me);
        glib::spawn_future_local(async move {
            while let Ok((g, n)) = hear.recv().await {
                let Some(me) = weak.upgrade() else { return };
                if g == me.generation.get() && !me.closed.get() { me.heard(n) }
            }
        });
        let weak = Rc::downgrade(&me);
        me.again.connect_clicked(move |_| if let Some(m) = weak.upgrade() { m.enter(Phase::Connecting); m.connect(0) });
        // The window has no size until it is on the screen.
        let (weak, gone) = (Rc::downgrade(&me), Rc::new(gone));
        me.window.connect_close_request(move |_| { if let Some(m) = weak.upgrade() { m.close() } gone(); glib::Propagation::Proceed });
        me.enter(Phase::Connecting);
        me.window.present();
        let m = Rc::downgrade(&me);
        glib::timeout_add_local_once(Duration::from_millis(250), move || if let Some(m) = m.upgrade() { m.connect(0) });
        me
    }

    fn enter(&self, p: Phase) {
        self.said.set_label(match &p { Phase::Connecting => "Waking it up", Phase::Reconnecting => "Lost it for a moment", Phase::Failed(why) => why, Phase::Live => "" });
        self.again.set_visible(matches!(p, Phase::Failed(_)));
        self.words.set_visible(p != Phase::Live);
        self.tools.set_sensitive(p == Phase::Live);
        self.cover.set_visible(true);
        self.since.set(Instant::now());
        *self.phase.borrow_mut() = p;
    }

    /// The computer riding on its line, which draws the edge of the window once there is a picture.
    fn draw_cover(self: &Rc<Self>) {
        let (weak, began) = (Rc::downgrade(self), Instant::now());
        self.cover.set_draw_func(move |_, cr, w, h| {
            let Some(m) = weak.upgrade() else { return };
            let (w, h, t, since) = (w as f64, h as f64, began.elapsed().as_secs_f64(), m.since.get().elapsed().as_secs_f64());
            let loops = draw::loops(w / 2.0, h / 2.0, 260.0, t);
            let phase = m.phase.borrow().clone();
            match &phase {
                Phase::Live => draw::yellow_line(cr, &draw::between(&loops, &draw::frame(2.5, 2.5, w - 5.0, h - 5.0, 10.0, draw::COUNT), (since / 0.7).min(1.0))),
                p => {
                    draw::face(cr, w / 2.0 - 60.0, h / 2.0 - 114.0, 92.0, m.computer.system == "mac", if matches!(p, Phase::Failed(_)) { draw::Mood::Asleep } else { draw::Mood::Looking }, (t / 0.28) as i32 % 4);
                    draw::yellow_line(cr, &loops);
                }
            }
        });
        let weak = Rc::downgrade(self);
        self.cover.add_tick_callback(move |c, _| {
            let Some(m) = weak.upgrade() else { return glib::ControlFlow::Break };
            if *m.phase.borrow() == Phase::Live && m.since.get().elapsed() > Duration::from_millis(1000) { c.set_visible(false) } else { c.queue_draw() }
            glib::ControlFlow::Continue
        });
    }

    fn make_tools(self: &Rc<Self>) {
        self.tools.append(&self.news);
        let add = |icon: &str, tip: &str, act: Box<dyn Fn(&Rc<Self>, &gtk::Button)>| {
            let (b, weak) = (gtk::Button::builder().icon_name(icon).tooltip_text(tip).css_classes(["flat"]).focus_on_click(false).build(), Rc::downgrade(self));
            b.connect_clicked(move |b| if let Some(m) = weak.upgrade() { act(&m, b) });
            self.tools.append(&b);
        };
        add("mail-attachment-symbolic", "Send files", Box::new(|m, _| {
            let weak = Rc::downgrade(m);
            gtk::FileDialog::new().open_multiple(Some(&m.window), gio::Cancellable::NONE, move |r| {
                let (Some(m), Ok(l)) = (weak.upgrade(), r) else { return };
                m.send_files(l.iter::<gio::File>().filter_map(|f| f.ok()?.path()).collect());
            });
        }));
        add("audio-volume-high-symbolic", "Sound", Box::new(|m, b| {
            let on = m.speaker.lock().unwrap().is_none();
            m.set_sound(on);
            b.set_icon_name(if on { "audio-volume-high-symbolic" } else { "audio-volume-muted-symbolic" });
        }));
        add("microphone-disabled-symbolic", "Microphone", Box::new(|m, b| {
            let on = m.recorder.borrow().is_none();
            *m.recorder.borrow_mut() = None;
            m.send(&Message::Microphone { on });
            if let Some(c) = m.client.borrow().as_ref().filter(|_| on) {
                let c = Arc::downgrade(c);
                *m.recorder.borrow_mut() = Sound::record(move |f| if let Some(c) = c.upgrade() { c.speak(f) });
            }
            b.set_icon_name(if m.recorder.borrow().is_some() { "audio-input-microphone-symbolic" } else { "microphone-disabled-symbolic" });
        }));
        add("view-fullscreen-symbolic", "Full screen (Ctrl+Super+F)", Box::new(|m, _| m.toggle_fullscreen()));
    }

    fn toggle_fullscreen(&self) { if self.window.is_fullscreen() { self.window.unfullscreen() } else { self.window.fullscreen() } }

    // MARK: Connection

    fn request(&self) -> StreamRequest {
        let k = self.window.surface().map_or(1.0, |s| s.scale());
        let rate = self.window.surface().and_then(|s| s.display().monitor_at_surface(&s)).map_or(60, |m| (m.refresh_rate() + 500) / 1000);
        StreamRequest { width: (self.picture.width() as f64 * k) as i64, height: (self.picture.height() as f64 * k) as i64, scale: k, frame_rate: rate.clamp(30, 120) as i64, bitrate: 50_000_000, codec: Codec::Hevc }.clamped()
    }

    fn connect(self: &Rc<Self>, attempt: u32) {
        let (computer, tell, g) = (self.computer.clone(), self.tell.clone(), self.generation.get() + 1);
        self.generation.set(g);
        thread::spawn(move || {
            for i in 0..=attempt {
                if let Ok(c) = computer.connect(&bubble_host::place::identity(), &me()) { let _ = tell.send_blocking((g, News::Up(c))); return }
                if i < attempt { thread::sleep(Duration::from_secs(1)) }
            }
            let _ = tell.send_blocking((g, News::Down));
        });
    }

    fn begin(self: &Rc<Self>, c: Arc<Client>) {
        let (r, g, tell) = (self.request(), self.generation.get(), self.tell.clone());
        *self.asked.borrow_mut() = Some(r.clone());
        self.host.set(None);
        let (weak, t) = (Arc::downgrade(&c), tell.clone());
        let folder = glib::user_special_dir(glib::UserDirectory::Downloads).unwrap_or_else(glib::home_dir);
        let transfers = Transfers::new(folder, move |m| if let Some(c) = weak.upgrade() { c.send(m) }, move |e| { let _ = t.send_blocking((g, News::File(e))); });
        *self.files.borrow_mut() = Some(transfers.clone());
        // Decoding has its own thread, so that it never holds up the network.
        let (frames, queue) = std::sync::mpsc::channel::<(Codec, bool, Vec<u8>)>();
        let (weak, t, shown) = (Arc::downgrade(&c), tell.clone(), self.shown.clone());
        thread::spawn(move || {
            let mut view: Option<(Codec, View)> = None;
            let mut whole = false;
            while let Ok((codec, key, data)) = queue.recv() {
                if view.as_ref().is_none_or(|v| v.0 != codec) { view = View::open(codec == Codec::Hevc).map(|v| (codec, v)); whole = false }
                let Some((_, v)) = &mut view else { continue };
                if !whole && !key { continue }
                let (p, good) = v.decode(&data);
                whole = good;
                if !good { if let Some(c) = weak.upgrade() { c.ask_for_keyframe() } }
                let Some(p) = p else { continue };
                let texture = gdk::MemoryTexture::new(p.width as i32, p.height as i32, gdk::MemoryFormat::B8g8r8x8, &glib::Bytes::from_owned(p.pixels), p.stride);
                if shown.fetch_add(1, SeqCst) == 0 { println!("decoding on the {}", if v.hardware() { "graphics card" } else { "processor" }) }
                if t.send_blocking((g, News::Picture(texture.upcast()))).is_err() { return }
            }
        });
        let (speaker, codec) = (self.speaker.clone(), Arc::new(Mutex::new(r.codec)));
        c.start(r, move |e| {
            let news = match e {
                Event::Frame(f) => { let _ = frames.send((*codec.lock().unwrap(), f.keyframe, f.data)); return }
                Event::Sound(all) => { if let Some(s) = speaker.lock().unwrap().as_mut() { for f in all { s.play(f.as_deref()) } } return }
                Event::Message(m) => match transfers.received(m) {
                    Some(m) => { if let Message::Started { codec: c, .. } = &m { *codec.lock().unwrap() = *c } News::Message(m) }
                    None => return,
                },
                Event::Cursor(c) => News::Cursor(c),
                Event::Closed => News::Down,
            };
            let _ = tell.send_blocking((g, news));
        });
        *self.client.borrow_mut() = Some(c);
    }

    fn heard(self: &Rc<Self>, n: News) {
        match n {
            News::Up(c) => self.begin(c),
            News::Down => {
                let had = self.client.borrow_mut().take().is_some();
                *self.files.borrow_mut() = None;
                *self.recorder.borrow_mut() = None;
                self.held.borrow_mut().clear();
                self.buttons.borrow_mut().clear();
                if matches!(*self.phase.borrow(), Phase::Failed(_)) { return }
                if had { self.enter(Phase::Reconnecting); self.connect(6) } else { self.enter(Phase::Failed("Check that it's awake and that Bubble is on there.".into())) }
            }
            News::Picture(t) => self.picture.set_paintable(Some(&t)),
            News::Cursor(c) => {
                if self.host.get().is_none_or(|h| h.visible != c.visible) && !c.visible { self.picture.set_cursor_from_name(Some("none")) }
                self.host.set(Some(c));
            }
            News::File(e) => {
                self.news.set_label(&match e {
                    files::Event::Received(p) => format!("{} is in Downloads", p.file_name().unwrap_or_default().to_string_lossy()),
                    files::Event::Sent(n) => format!("Sent {n}"),
                    files::Event::Failed(n) => format!("{n} didn't make it"),
                });
                let l = self.news.clone();
                glib::timeout_add_seconds_local_once(5, move || l.set_label(""));
            }
            News::Message(m) => match m {
                Message::Started { width, height, scale, .. } => {
                    self.desktop.set((width as f64 / scale, height as f64 / scale));
                    if *self.phase.borrow() != Phase::Live {
                        self.enter(Phase::Live);
                        self.picture.grab_focus();
                        self.set_sound(true);
                    }
                }
                Message::CursorImage { png, width, height, hot_x, hot_y } => if let Some(c) = draw::cursor(&png, width, height, (hot_x, hot_y)) { self.picture.set_cursor(Some(&c)) },
                Message::Problem { message } => self.enter(Phase::Failed(message)),
                Message::Clipboard { text } => { *self.copied.borrow_mut() = Some(text.clone()); self.window.clipboard().set_text(&text) }
                Message::ClipboardImage { png } => if let Ok(t) = gdk::Texture::from_bytes(&glib::Bytes::from_owned(png)) { self.window.clipboard().set_texture(&t) },
                _ => {}
            },
        }
    }

    fn close(&self) {
        self.closed.set(true);
        self.let_go();
        if let Some(c) = self.client.borrow_mut().take() { c.end() }
        *self.recorder.borrow_mut() = None;
        *self.speaker.lock().unwrap() = None;
        *self.files.borrow_mut() = None;
    }

    fn send(&self, m: &Message) { if let Some(c) = self.client.borrow().as_ref() { c.send(m) } }
    fn live(&self) -> bool { *self.phase.borrow() == Phase::Live }
    fn set_sound(&self, on: bool) {
        self.send(&Message::Sound { on });
        *self.speaker.lock().unwrap() = if on { Speaker::start() } else { None };
    }
    fn send_files(&self, paths: Vec<PathBuf>) {
        if let Some(f) = self.files.borrow().as_ref() { for p in paths { if let Err(e) = f.send(&p) { self.news.set_label(&e) } } }
    }

    // MARK: Input

    /// Where something in the picture is over there.
    fn place(&self, x: f64, y: f64) -> (f64, f64) {
        let ((dw, dh), (w, h)) = (self.desktop.get(), (self.picture.width() as f64, self.picture.height() as f64));
        if dw <= 0.0 || dh <= 0.0 || w <= 0.0 || h <= 0.0 { return (0.0, 0.0) }
        let k = (w / dw).min(h / dh);
        (((x - (w - dw * k) / 2.0) / k).clamp(0.0, dw - 1.0), ((y - (h - dh * k) / 2.0) / k).clamp(0.0, dh - 1.0))
    }
    pub fn point(&self, x: f64, y: f64) {
        if let (true, Some(h), Some(c)) = (self.live(), self.host.get(), self.client.borrow().as_ref()) { let (x, y) = self.place(x, y); c.point(&h, x, y) }
    }
    pub fn press(&self, b: Button, down: bool) {
        let mut held = self.buttons.borrow_mut();
        if !self.live() || held.contains(&b) == down { return }
        if down {
            held.push(b);
            let (last, when, n) = self.clicks.get();
            let quick = when.is_some_and(|t| t.elapsed() < Duration::from_millis(400)) && last == b as u32;
            self.clicks.set((b as u32, Some(Instant::now()), if quick { n % 3 + 1 } else { 1 }));
        } else { held.retain(|x| *x != b) }
        if let Some(c) = self.client.borrow().as_ref() { c.button(b, down, self.clicks.get().2) }
    }
    pub fn key(&self, code: u32, down: bool) -> bool {
        let Some(usage) = code.checked_sub(8).and_then(keys::usage) else { return false };
        if !self.live() { return false }
        let new = if down { self.held.borrow_mut().insert(usage) } else { self.held.borrow_mut().remove(&usage) };
        // Linux repeats held keys by itself; macOS needs to be told.
        if new || (down && self.computer.system == "mac") { self.send(&Message::Key { usage, down }) }
        true
    }
    /// Nothing may stay down over there once this window isn't in use.
    fn let_go(&self) {
        for usage in self.held.borrow_mut().drain() { self.send(&Message::Key { usage, down: false }) }
        let held: Vec<_> = self.buttons.borrow_mut().drain(..).collect();
        if let Some(c) = self.client.borrow().as_ref() { for b in held { c.button(b, false, 1) } }
    }

    fn listen(self: &Rc<Self>) {
        let motion = gtk::EventControllerMotion::new();
        let w = Rc::downgrade(self);
        motion.connect_motion(move |_, x, y| if let Some(m) = w.upgrade() { m.point(x, y) });
        self.picture.add_controller(motion);

        let raw = gtk::EventControllerLegacy::new();
        let w = Rc::downgrade(self);
        raw.connect_event(move |_, e| {
            let (Some(m), Some(b)) = (w.upgrade(), e.downcast_ref::<gdk::ButtonEvent>()) else { return glib::Propagation::Proceed };
            let which = match b.button() { 1 => Button::Left, 2 => Button::Middle, 3 => Button::Right, _ => return glib::Propagation::Proceed };
            if e.event_type() == gdk::EventType::ButtonPress { m.picture.grab_focus(); }
            m.press(which, e.event_type() == gdk::EventType::ButtonPress);
            glib::Propagation::Stop
        });
        self.picture.add_controller(raw);

        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::BOTH_AXES);
        let w = Rc::downgrade(self);
        scroll.connect_scroll(move |s, dx, dy| {
            // Here down is positive; over there it is what the content does.
            let k = if s.unit() == gdk::ScrollUnit::Wheel { -53.0 } else { -1.0 };
            if let Some(c) = w.upgrade().filter(|m| m.live()).and_then(|m| m.client.borrow().clone()) { c.step(Step { scroll_x: dx * k, scroll_y: dy * k, ..Default::default() }) }
            glib::Propagation::Stop
        });
        self.picture.add_controller(scroll);

        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let w = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, k, code, state| {
            let Some(m) = w.upgrade() else { return glib::Propagation::Proceed };
            // The one shortcut kept here: in and out of full screen.
            if matches!(k, gdk::Key::f | gdk::Key::F) && state.contains(gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SUPER_MASK) { m.let_go(); m.toggle_fullscreen(); return glib::Propagation::Stop }
            if m.key(code, true) { glib::Propagation::Stop } else { glib::Propagation::Proceed }
        });
        let w = Rc::downgrade(self);
        keys.connect_key_released(move |_, _, code, _| { if let Some(m) = w.upgrade() { m.key(code, false); } });
        self.window.add_controller(keys);

        // The desktop's own shortcuts, such as Super, go over there too.
        let w = Rc::downgrade(self);
        self.window.connect_is_active_notify(move |win| {
            let Some(m) = w.upgrade() else { return };
            if let Some(t) = win.surface().and_downcast::<gdk::Toplevel>() { if win.is_active() { t.inhibit_system_shortcuts(None::<&gdk::Event>) } else { t.restore_system_shortcuts() } }
            if win.is_active() { m.share_clipboard() } else { m.let_go() }
        });

        let drop = gtk::DropTarget::new(gdk::FileList::static_type(), gdk::DragAction::COPY);
        let w = Rc::downgrade(self);
        drop.connect_drop(move |_, v, _, _| {
            let (Some(m), Ok(l)) = (w.upgrade(), v.get::<gdk::FileList>()) else { return false };
            m.send_files(l.files().iter().filter_map(|f| f.path()).collect());
            true
        });
        self.picture.add_controller(drop);

        // Dragging an edge passes through many sizes; only the last one matters.
        let (w, last) = (Rc::downgrade(self), Cell::new((0, 0)));
        glib::timeout_add_local(Duration::from_millis(300), move || {
            let Some(m) = w.upgrade().filter(|m| !m.closed.get()) else { return glib::ControlFlow::Break };
            let now = (m.picture.width(), m.picture.height());
            if last.replace(now) == now && m.live() && now.0 > 50 {
                let r = m.request();
                if m.asked.borrow().as_ref() != Some(&r) { *m.asked.borrow_mut() = Some(r.clone()); m.send(&Message::Start { request: r }) }
            }
            glib::ControlFlow::Continue
        });

        let w = Rc::downgrade(self);
        self.window.clipboard().connect_changed(move |_| if let Some(m) = w.upgrade() { m.share_clipboard() });
    }

    /// What was copied here since last time.
    fn share_clipboard(self: &Rc<Self>) {
        let (c, w) = (self.window.clipboard(), Rc::downgrade(self));
        if self.closed.get() || !self.live() || c.is_local() || !self.window.is_active() { return }
        glib::spawn_future_local(async move {
            if c.formats().contains_type(glib::Type::STRING) {
                let Ok(Some(t)) = c.read_text_future().await else { return };
                let Some(m) = w.upgrade() else { return };
                if m.copied.borrow().as_deref() == Some(t.as_str()) { return }
                *m.copied.borrow_mut() = Some(t.to_string());
                m.send(&Message::Clipboard { text: t.into() });
            } else if c.formats().contains_type(gdk::Texture::static_type()) {
                let Ok(Some(t)) = c.read_texture_future().await else { return };
                let png = t.save_to_png_bytes();
                if let Some(m) = w.upgrade().filter(|_| png.len() < 16 << 20) { m.send(&Message::ClipboardImage { png: png.to_vec() }) }
            }
        });
    }

    /// For the test.
    pub fn status(&self) -> String { format!("live {} desktop {:?} frames {} pointer {:?}", self.live(), self.desktop.get(), self.shown.load(SeqCst), self.host.get().map(|h| (h.x, h.y))) }
}
