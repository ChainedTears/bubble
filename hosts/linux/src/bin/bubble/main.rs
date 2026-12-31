//! Bubble's window: share this computer, or connect to another one.
mod draw;
mod remote;

use bubble_host::{client::{self, Computer, Invite}, code::TypedCode, place};
use draw::Mood;
use gtk::{gdk, gio, glib, prelude::*};
use remote::Remote;
use std::{cell::{Cell, RefCell}, collections::HashMap, fs, rc::Rc, time::Duration};

pub fn me() -> String { let n = place::hostname(); if n.is_empty() { "Linux".into() } else { n } }

fn main() -> glib::ExitCode {
    let app = gtk::Application::builder().application_id("app.bubble.Bubble").build();
    app.connect_startup(|_| style());
    app.connect_activate(|app| if let Some(w) = app.windows().first() { w.present() } else { Main::open(app) });
    app.run_with_args::<&str>(&[])
}

fn style() {
    let wants = gio::SettingsSchemaSource::default().and_then(|s| s.lookup("org.gnome.desktop.interface", true)).filter(|s| s.has_key("color-scheme"))
        .is_some_and(|_| gio::Settings::new("org.gnome.desktop.interface").string("color-scheme") == "prefer-dark");
    let s = gtk::Settings::default().expect("a display");
    let dark = wants || s.is_gtk_application_prefer_dark_theme();
    s.set_gtk_application_prefer_dark_theme(dark);
    draw::set_dark(dark);
    let colors = if dark { "@define-color paper #0B0B0B; @define-color ink #F6F4EF; @define-color mute #A3A3A3; @define-color line #2B2B2B; @define-color yellow #F8CF57;" }
        else { "@define-color paper #FBF9F5; @define-color ink #191615; @define-color mute #6E655E; @define-color line #E6DDD1; @define-color yellow #F6C744;" };
    let css = gtk::CssProvider::new();
    css.load_from_string(&(colors.to_string() + include_str!("style.css")));
    gtk::style_context_add_provider_for_display(&gdk::Display::default().expect("a display"), &css, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION);
}

fn label(text: &str, class: &str) -> gtk::Label { gtk::Label::builder().label(text).css_classes([class]).halign(gtk::Align::Start).xalign(0.0).wrap(true).build() }
fn button(text: &str, class: &str) -> gtk::Button { gtk::Button::builder().label(text).css_classes([class]).halign(gtk::Align::Start).build() }
fn column(spacing: i32) -> gtk::Box { gtk::Box::new(gtk::Orientation::Vertical, spacing) }
fn empty(b: &gtk::Box) { while let Some(c) = b.first_child() { b.remove(&c) } }

/// Runs something slow elsewhere, and then its result here.
fn after<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static, then: impl FnOnce(T) + 'static) {
    glib::spawn_future_local(async move { if let Ok(v) = gio::spawn_blocking(work).await { then(v) } });
}
fn systemctl(args: &[&str]) -> bool { std::process::Command::new("systemctl").arg("--user").args(args).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status().is_ok_and(|s| s.success()) }
/// Sharing needs GNOME's own way of recording and controlling the screen.
fn can_share() -> bool { std::env::var("XDG_CURRENT_DESKTOP").is_ok_and(|d| d.to_uppercase().contains("GNOME")) }

struct Main {
    app: gtk::Application,
    window: gtk::ApplicationWindow,
    share: gtk::Box,
    connect: gtk::Box,
    computers: RefCell<Vec<Computer>>,
    up: RefCell<HashMap<String, bool>>,
    open: RefCell<HashMap<String, Rc<Remote>>>,
    /// What the Share page last showed, so that it is rebuilt only on changes.
    seen: RefCell<Option<Option<String>>>,
    invite: RefCell<Option<(String, String)>>,
    adding: Cell<bool>,
}

impl Main {
    fn open(app: &gtk::Application) {
        let window = gtk::ApplicationWindow::builder().application(app).title("Bubble").default_width(440).resizable(false).build();
        window.set_titlebar(Some(&gtk::HeaderBar::builder().title_widget(&gtk::Label::new(None)).css_classes(["flat"]).build()));
        let (share, connect) = (column(18), column(20));
        let pages = gtk::Stack::builder().transition_type(gtk::StackTransitionType::SlideLeftRight).vhomogeneous(false).interpolate_size(true).build();
        pages.add_named(&share, Some("share"));
        pages.add_named(&connect, Some("connect"));
        let all = column(22);
        all.add_css_class("page");
        let words = gtk::Box::new(gtk::Orientation::Horizontal, 24);
        let (one, two) = (button("Share", "word"), button("Connect", "word"));
        // One marker line that slides under whichever word is chosen.
        let at = Rc::new(Cell::new((0.0, 90.0)));
        let line = { let at = at.clone(); draw::boiling(380, 10, move |cr, _, h, seed| { let (x, w) = at.get(); draw::marker(cr, x + 3.0, h / 2.0, w - 6.0, seed) }) };
        let pick = {
            let (one, two, pages, at, line, words) = (one.clone(), two.clone(), pages.clone(), at.clone(), line.clone(), words.clone());
            Rc::new(move |second: bool| {
                let (on, off) = if second { (&two, &one) } else { (&one, &two) };
                on.add_css_class("on"); off.remove_css_class("on");
                pages.set_visible_child_name(if second { "connect" } else { "share" });
                let to = on.compute_bounds(&words).map_or((0.0, 90.0), |b| (b.x() as f64, b.width() as f64));
                let (from, began, at) = (at.get(), std::time::Instant::now(), at.clone());
                line.add_tick_callback(move |l, _| {
                    let t = (began.elapsed().as_secs_f64() / 0.35).min(1.0);
                    let e = 1.0 - (1.0 - t).powi(3);
                    at.set((from.0 + (to.0 - from.0) * e, from.1 + (to.1 - from.1) * e));
                    l.queue_draw();
                    if t < 1.0 { glib::ControlFlow::Continue } else { glib::ControlFlow::Break }
                });
                let _ = fs::write(place::folder().join("page"), if second { "connect" } else { "share" });
            })
        };
        words.append(&one); words.append(&two);
        let top = column(0);
        top.append(&words); top.append(&line);
        all.append(&top);
        all.append(&pages);
        window.set_child(Some(&all));
        { let p = pick.clone(); one.connect_clicked(move |_| p(false)); }
        { let p = pick.clone(); two.connect_clicked(move |_| p(true)); }
        let computers = fs::read(place::folder().join("computers.json")).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
        let m = Rc::new(Self { app: app.clone(), window, share, connect, computers: RefCell::new(computers), up: Default::default(), open: Default::default(), seen: Default::default(), invite: Default::default(), adding: Cell::new(false) });
        m.show_computers();
        m.look();
        let start = fs::read_to_string(place::folder().join("page")).map_or(!can_share(), |p| p == "connect");
        m.window.present();
        glib::idle_add_local_once(move || pick(start));
        let w = Rc::downgrade(&m);
        glib::timeout_add_seconds_local(2, move || { let Some(m) = w.upgrade() else { return glib::ControlFlow::Break }; m.look(); glib::ControlFlow::Continue });
        // The window's own life is the program's.
        let keep = Cell::new(Some(m.clone()));
        m.window.connect_destroy(move |_| drop(keep.take()));
        crate::test::run(&m);
    }

    /// Asks the service how it is, and which computers are awake.
    fn look(self: &Rc<Self>) {
        let w = Rc::downgrade(self);
        after(|| place::ask(b"status").ok(), move |s| {
            let Some(m) = w.upgrade() else { return };
            // A code that was just used has done its job.
            let devices = |s: &Option<Option<String>>| s.clone().flatten().map_or(0, |s| s.matches("device\t").count());
            if m.invite.borrow().is_some() && devices(&Some(s.clone())) > devices(&m.seen.borrow()) { *m.invite.borrow_mut() = None; *m.seen.borrow_mut() = None }
            if m.seen.borrow().as_ref() == Some(&s) { return }
            *m.seen.borrow_mut() = Some(s.clone());
            m.show_sharing(s);
        });
        for c in self.computers.borrow().iter().cloned() {
            let w = Rc::downgrade(self);
            after(move || (c.answers(), c.key), move |(up, key)| {
                let Some(m) = w.upgrade() else { return };
                if m.up.borrow_mut().insert(key, up) != Some(up) { m.show_computers() }
            });
        }
    }
    fn redo(self: &Rc<Self>) { *self.seen.borrow_mut() = None; self.look() }

    // MARK: Share

    fn show_sharing(self: &Rc<Self>, status: Option<String>) {
        let b = &self.share;
        empty(b);
        let Some(status) = status else {
            if !can_share() { b.append(&label("Sharing this computer needs the GNOME desktop. You can still connect to others.", "mute")); return }
            b.append(&label("Reach this computer from your iPhone or another computer.", "mute"));
            let on = button("Turn on sharing", "solid");
            let w = Rc::downgrade(self);
            on.connect_clicked(move |b| {
                b.set_sensitive(false);
                let (w, b) = (w.clone(), b.clone());
                after(|| { let _ = std::process::Command::new("bubble-host").arg("enable").status(); std::thread::sleep(Duration::from_millis(700)) }, move |_| { b.set_sensitive(true); if let Some(m) = w.upgrade() { m.redo() } });
            });
            b.append(&on);
            return;
        };
        let (hint, w) = (label("Log out and in once to finish setting up.", "device"), Rc::downgrade(self));
        hint.set_visible(false);
        b.append(&hint);
        after(|| std::process::Command::new("gnome-extensions").args(["list", "--active"]).output().is_ok_and(|o| o.status.success() && !String::from_utf8_lossy(&o.stdout).contains("bubble@personal")), move |missing| if w.upgrade().is_some() { hint.set_visible(missing) });
        let lines: Vec<Vec<&str>> = status.lines().map(|l| l.split('\t').collect()).collect();
        let connected = lines.iter().find(|l| l[0] == "connected").and_then(|l| l.get(1));
        let devices: Vec<_> = lines.iter().filter(|l| l[0] == "device" && l.len() > 2).collect();
        b.append(&label(&match connected { Some(n) => format!("{n} is connected"), None if devices.is_empty() => "Reach this computer from your iPhone or another computer.".into(), None => "Ready when you are.".into() }, "mute"));
        if let Some((url, typed)) = &*self.invite.borrow() {
            b.append(&code(url));
            b.append(&label("Scan this with Bubble on your iPhone, or type this on another computer:", "mute"));
            let t = label(typed, "code");
            t.set_selectable(true); t.set_wrap(false);
            b.append(&t);
            b.append(&label("It works once, for five minutes. After that the device can always connect.", "small"));
            let cancel = button("Cancel", "link");
            let w = Rc::downgrade(self);
            cancel.connect_clicked(move |_| if let Some(m) = w.upgrade() { *m.invite.borrow_mut() = None; after(|| place::ask(b"cancel"), |_| {}); m.redo() });
            b.append(&cancel);
        } else {
            let row = gtk::Box::new(gtk::Orientation::Horizontal, 14);
            let show = button(if devices.is_empty() { "Show the code" } else { "Add another device" }, "solid");
            let w = Rc::downgrade(self);
            show.connect_clicked(move |_| if let Some(m) = w.upgrade() { m.make_code() });
            row.append(&show);
            if connected.is_some() {
                let stop = button("Disconnect", "link");
                let w = Rc::downgrade(self);
                stop.connect_clicked(move |_| { let w = w.clone(); after(|| place::ask(b"disconnect"), move |_| if let Some(m) = w.upgrade() { m.redo() }) });
                row.append(&stop);
            }
            b.append(&row);
        }
        for d in devices {
            let (row, forget) = (gtk::Box::new(gtk::Orientation::Horizontal, 8), button("Forget", "link"));
            let name = label(d[2], "device");
            name.set_hexpand(true);
            row.append(&name); row.append(&forget);
            let (w, ask) = (Rc::downgrade(self), [b"forget\0", d[1].as_bytes()].concat());
            forget.connect_clicked(move |_| { let (w, ask) = (w.clone(), ask.clone()); after(move || place::ask(&ask), move |_| if let Some(m) = w.upgrade() { m.redo() }) });
            b.append(&row);
        }
        let row = gtk::Box::builder().spacing(8).css_classes(["foot"]).build();
        let words = label("Start with this computer", "plain");
        words.set_hexpand(true);
        let switch = gtk::Switch::builder().valign(gtk::Align::Center).build();
        row.append(&words); row.append(&switch);
        b.append(&row);
        after(|| systemctl(&["is-enabled", "--quiet", "bubble-host"]), move |on| {
            switch.set_active(on);
            switch.connect_active_notify(|s| { let on = s.is_active(); after(move || systemctl(&[if on { "enable" } else { "disable" }, "bubble-host"]), |_| {}) });
        });
    }

    fn make_code(self: &Rc<Self>) {
        let w = Rc::downgrade(self);
        after(|| place::ask(b"pair").ok(), move |a| {
            let (Some(m), Some(a)) = (w.upgrade(), a) else { return };
            let (url, typed) = a.split_once('\n').unwrap_or((&a, ""));
            *m.invite.borrow_mut() = Some((url.into(), typed.into()));
            m.redo();
            let (w, url) = (Rc::downgrade(&m), url.to_string());
            glib::timeout_add_seconds_local_once(300, move || if let Some(m) = w.upgrade() { if m.invite.borrow().as_ref().is_some_and(|i| i.0 == url) { *m.invite.borrow_mut() = None; m.redo() } });
        });
    }

    // MARK: Connect

    fn save(&self) {
        let part = place::folder().join("computers.part");
        if serde_json::to_vec_pretty(&*self.computers.borrow()).ok().is_some_and(|d| fs::write(&part, d).is_ok()) { let _ = fs::rename(part, place::folder().join("computers.json")); }
    }

    fn show_computers(self: &Rc<Self>) {
        // Typing isn't interrupted.
        if self.connect.last_child().and_then(|c| c.downcast::<gtk::Box>().ok()).is_some_and(|b| b.has_css_class("adding") && b.focus_child().is_some()) && !self.adding.get() { return }
        let b = &self.connect;
        empty(b);
        for c in self.computers.borrow().iter() { b.append(&self.tile(c)) }
        let none = self.computers.borrow().is_empty();
        if none { b.append(&label("Open Bubble on another computer and show its code. You only do this once for each one.", "mute")) }
        let field = self.field();
        if none { b.append(&field) } else {
            let add = button("Add a computer", "solid");
            let (b2, field) = (b.clone(), field);
            add.connect_clicked(move |a| { b2.remove(a); if field.parent().is_none() { b2.append(&field) } field.child_focus(gtk::DirectionType::TabForward); });
            b.append(&add);
        }
    }

    fn tile(self: &Rc<Self>, c: &Computer) -> gtk::Button {
        let up = self.up.borrow().get(&c.key).copied();
        let (mac, mood) = (c.system == "mac", match up { None => Mood::Looking, Some(true) => Mood::Awake, _ => Mood::Asleep });
        let all = column(0);
        let art = draw::boiling(376, 84, move |cr, w, _, seed| {
            draw::face(cr, 6.0, 2.0, 74.0, mac, mood, seed);
            let (r, g, b) = if up == Some(true) { draw::yellow() } else { draw::ink() };
            cr.set_source_rgb(r, g, b); cr.set_line_width(5.0); cr.set_line_cap(gtk::cairo::LineCap::Round);
            cr.move_to(2.5, 81.0); cr.line_to(w - 2.5, 81.0);
            let _ = cr.stroke();
        });
        all.append(&art);
        let row = gtk::Box::builder().spacing(8).margin_top(6).build();
        let name = label(&c.name, "device");
        name.set_hexpand(true);
        row.append(&name);
        row.append(&label(match up { None => "Looking for it", Some(true) => "Ready", _ => "Not answering" }, "small"));
        all.append(&row);
        let t = gtk::Button::builder().child(&all).css_classes(["tile"]).build();
        let (w, k) = (Rc::downgrade(self), c.key.clone());
        t.connect_clicked(move |_| if let Some(m) = w.upgrade() { m.start(&k) });
        // Press and hold, or right-click: rename and remove.
        let menu = { let (w, k, t) = (Rc::downgrade(self), c.key.clone(), t.downgrade()); Rc::new(move || if let (Some(m), Some(t)) = (w.upgrade(), t.upgrade()) { m.menu(&k, &t) }) };
        let right = gtk::GestureClick::builder().button(3).build();
        { let menu = menu.clone(); right.connect_pressed(move |_, _, _, _| menu()); }
        let hold = gtk::GestureLongPress::new();
        hold.connect_pressed(move |g, _, _| { g.set_state(gtk::EventSequenceState::Claimed); menu() });
        t.add_controller(right); t.add_controller(hold);
        t
    }

    fn menu(self: &Rc<Self>, key: &str, on: &gtk::Button) {
        let Some(c) = self.computers.borrow().iter().find(|c| c.key == key).cloned() else { return };
        let (pop, all) = (gtk::Popover::new(), column(10));
        let name = gtk::Entry::builder().text(&c.name).build();
        let remove = button("Remove", "link");
        all.append(&name); all.append(&remove);
        pop.set_child(Some(&all));
        pop.set_parent(on);
        let (w, k) = (Rc::downgrade(self), key.to_string());
        let p = pop.clone();
        name.connect_activate(move |e| {
            let (Some(m), t) = (w.upgrade(), e.text().trim().to_string()) else { return };
            p.popdown();
            if !t.is_empty() { if let Some(c) = m.computers.borrow_mut().iter_mut().find(|c| c.key == k) { c.name = t } m.save() }
            let m = m.clone();
            glib::idle_add_local_once(move || m.show_computers());
        });
        let (w, k, p) = (Rc::downgrade(self), key.to_string(), pop.clone());
        remove.connect_clicked(move |_| {
            let Some(m) = w.upgrade() else { return };
            p.popdown();
            m.computers.borrow_mut().retain(|c| c.key != k);
            m.save();
            glib::idle_add_local_once(move || m.show_computers());
        });
        pop.connect_closed(|p| { let p = p.clone(); glib::idle_add_local_once(move || p.unparent()); });
        pop.popup();
    }

    fn start(self: &Rc<Self>, key: &str) {
        if let Some(r) = self.open.borrow().get(key) { r.window.present(); return }
        let Some(c) = self.computers.borrow().iter().find(|c| c.key == key).cloned() else { return };
        let (w, k) = (Rc::downgrade(self), key.to_string());
        let r = Remote::open(&self.app, &c, move || if let Some(m) = w.upgrade() { m.open.borrow_mut().remove(&k); });
        self.open.borrow_mut().insert(key.into(), r);
    }

    fn field(self: &Rc<Self>) -> gtk::Box {
        let all = column(8);
        all.add_css_class("adding");
        let e = gtk::Entry::builder().placeholder_text("XXXXX-XXXXX-XXXXX-XXXXX").css_classes(["typed"]).build();
        let said = label("The letters under the other computer's code.", "small");
        all.append(&e); all.append(&said);
        let w = Rc::downgrade(self);
        let act = move |e: &gtk::Entry, said: &gtk::Label| {
            let t = e.text().to_string();
            let what = Invite::parse(&t).map(Ok).or_else(|| TypedCode::parse(&t).map(Err));
            let (Some(m), Some(what)) = (w.upgrade(), what) else { return said.set_label("That isn't a whole code. It has 20 letters and digits.") };
            if m.adding.replace(true) { return }
            e.set_sensitive(false);
            said.set_label("Saying hello");
            let (e, said) = (e.clone(), said.clone());
            let port = std::env::var("BUBBLE_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(47600);
            after(move || {
                let i = match what { Ok(i) => i, Err(c) => client::find(&c, port)? };
                client::pair(&i, &place::identity(), &me()).ok()?;
                Some(Computer::new(&i))
            }, move |c| {
                if let Some(c) = c {
                    m.up.borrow_mut().insert(c.key.clone(), true);
                    let mut all = m.computers.borrow_mut();
                    if let Some(old) = all.iter_mut().find(|o| o.key == c.key) { old.addresses = c.addresses; old.port = c.port } else { all.push(c) }
                    drop(all);
                    m.save();
                    m.show_computers();
                } else {
                    e.set_sensitive(true);
                    said.set_label("That didn't work. Codes last five minutes and work once, so show a new one, and check that both computers are on the same network or Tailscale.");
                }
                m.adding.set(false);
            });
        };
        let act = Rc::new(act);
        { let (act, said) = (act.clone(), said.clone()); e.connect_activate(move |e| act(e, &said)); }
        e.connect_changed(move |e| if TypedCode::parse(&e.text()).is_some() { act(e, &said) });
        all
    }
}

/// The QR code, on white so that every phone can read it.
fn code(url: &str) -> gtk::DrawingArea {
    let q = qrcode::QrCode::with_error_correction_level(url, qrcode::EcLevel::L).expect("the link fits in a code");
    let (n, dots) = (q.width(), q.to_colors());
    let area = gtk::DrawingArea::builder().content_width(288).content_height(288).halign(gtk::Align::Start).build();
    area.set_draw_func(move |_, cr, w, h| {
        let (w, h) = (w as f64, h as f64);
        for (i, p) in draw::frame(0.0, 0.0, w, h, 18.0, 160).iter().enumerate() { if i == 0 { cr.move_to(p.0, p.1) } else { cr.line_to(p.0, p.1) } }
        cr.set_source_rgb(1.0, 1.0, 1.0);
        let _ = cr.fill();
        let k = ((w - 32.0) / n as f64).floor().max(1.0);
        let edge = ((w - k * n as f64) / 2.0).floor();
        cr.set_source_rgb(0.0, 0.0, 0.0);
        cr.set_antialias(gtk::cairo::Antialias::None);
        for (i, c) in dots.iter().enumerate() { if *c == qrcode::Color::Dark { cr.rectangle(edge + (i % n) as f64 * k, edge + (i / n) as f64 * k, k, k) } }
        let _ = cr.fill();
    });
    area
}

mod test {
    use super::*;
    use bubble_host::messages::Button;

    /// BUBBLE_TEST=<folder>: uses the window as a person would, against the
    /// computer whose code is in BUBBLE_CODE, or else against this one. See app-window-test.sh.
    pub fn run(m: &Rc<Main>) {
        let Some(folder) = std::env::var_os("BUBBLE_TEST").map(std::path::PathBuf::from) else { return };
        let m = m.clone();
        glib::spawn_future_local(async move {
            let wait = |ms| glib::timeout_future(Duration::from_millis(ms));
            let shot = |w: &gtk::Window, name: &str| {
                let p = gtk::WidgetPaintable::new(Some(w));
                let s = gtk::Snapshot::new();
                s.scale(2.0, 2.0);
                p.snapshot(&s, w.width() as f64, w.height() as f64);
                match (s.to_node(), w.renderer()) { (Some(n), Some(r)) => println!("TEST {name} {:?}", r.render_texture(&n, None).save_to_png(folder.join(name))), (n, r) => println!("TEST {name} nothing: {} {}", n.is_some(), r.is_some()) }
            };
            wait(2500).await;
            shot(m.window.upcast_ref(), "1-first.png");
            if place::ask(b"status").is_ok() {
                m.make_code();
                wait(2500).await;
                shot(m.window.upcast_ref(), "2-code.png");
            }
            let find = |b: &gtk::Widget| -> Option<gtk::Entry> { let mut c = b.first_child(); while let Some(w) = c { if let Some(e) = w.downcast_ref::<gtk::Entry>() { return Some(e.clone()) } if let Some(e) = w.first_child().and_downcast::<gtk::Entry>() { return Some(e) } c = w.next_sibling() } None };
            if let (Some(e), Ok(code)) = (find(m.connect.upcast_ref()), { let own = m.invite.borrow().as_ref().map(|i| i.1.clone()); std::env::var("BUBBLE_CODE").ok().or(own).ok_or(()) }) { e.set_text(&code); e.emit_activate(); }
            for _ in 0..60 { if !m.computers.borrow().is_empty() { break } wait(100).await }
            if let (Ok(n), Some(c)) = (std::env::var("BUBBLE_NAME"), m.computers.borrow_mut().first_mut()) { c.name = n }
            m.show_computers();
            println!("TEST paired {:?}", m.computers.borrow().iter().map(|c| &c.name).collect::<Vec<_>>());
            m.window.child().and_then(|c| c.last_child()).and_downcast::<gtk::Stack>().unwrap().set_visible_child_name("connect");
            wait(900).await;
            shot(m.window.upcast_ref(), "3-computer.png");
            let Some(k) = m.computers.borrow().first().map(|c| c.key.clone()) else { return m.window.close() };
            m.start(&k);
            let r = m.open.borrow()[&k].clone();
            wait(350).await;
            shot(&r.window, "4-waiting.png");
            for _ in 0..100 { if r.shown.load(std::sync::atomic::Ordering::SeqCst) > 5 { break } wait(100).await }
            wait(1500).await;
            for (x, y) in [(200.0, 150.0), (4000.0, 150.0), (320.0, 240.0)] { r.point(x, y); wait(300).await; println!("TEST pointed at {x},{y}: {}", r.status()) }
            r.press(Button::Left, true); wait(150).await; r.press(Button::Left, false);
            // Named only when taking pictures, which are better without a stray letter.
            if std::env::var_os("BUBBLE_NAME").is_none() { for (code, down) in [(133, true), (24, true), (24, false), (133, false)] { r.key(code, down); wait(200).await } }
            let before = r.shown.load(std::sync::atomic::Ordering::SeqCst);
            wait(3000).await;
            println!("TEST {} frames a second", (r.shown.load(std::sync::atomic::Ordering::SeqCst) - before) / 3);
            shot(&r.window, "5-live.png");
            r.window.set_default_size(900, 640);
            wait(2500).await;
            println!("TEST after resizing {}", r.status());
            r.window.close();
            wait(300).await;
            m.window.close();
        });
    }
}
