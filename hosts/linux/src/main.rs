//! bubble-host         run the service
//! bubble-host enable  set up sharing for this user, now and at every login
//! bubble-host pair    show a code for one phone to scan
//! bubble-host app-link  a link to build into one copy of the phone app
//! bubble-host send <files>  send files to the connected iPhone
//! bubble-host demo    fake frames, for testing the network code only
use base64::{engine::general_purpose::STANDARD, Engine};
use bubble_host::{code::TypedCode, desktop::Gnome, messages::*, place::{self, *}, server::*};
use std::{
    collections::HashSet, fs, io::{Read, Write}, os::unix::{ffi::OsStrExt, fs::{OpenOptionsExt, PermissionsExt}, net::{UnixListener, UnixStream}},
    path::PathBuf, sync::{atomic::{AtomicBool, Ordering::SeqCst}, Arc}, thread, time::Duration,
};

/// BUBBLE_PORT is for testing beside the real one.
fn port() -> u16 { std::env::var("BUBBLE_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(47600) }
const LIFETIME: Duration = Duration::from_secs(300);

/// One phone per line: key, then name.
fn phones() -> HashSet<Key> {
    fs::read_to_string(folder().join("phones")).unwrap_or_default().lines()
        .filter_map(|l| STANDARD.decode(l.split(' ').next()?).ok()?.try_into().ok()).collect()
}
fn remember(key: Key, name: &str) {
    if phones().contains(&key) { return }
    let line = format!("{} {}\n", STANDARD.encode(key), name.replace(char::is_control, " "));
    if let Err(e) = fs::OpenOptions::new().append(true).create(true).mode(0o600).open(folder().join("phones")).and_then(|mut f| f.write_all(line.as_bytes())) {
        eprintln!("could not remember this phone: {e}");
    }
    println!("paired with {name}");
}

/// The local name, then every IPv4 address, which includes Tailscale's.
fn addresses() -> Vec<String> {
    let mut out = vec![format!("{}.local", hostname())];
    let all = std::process::Command::new("ip").args(["-4", "-o", "addr", "show", "up"]).output().map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
    for l in all.lines() {
        let f: Vec<_> = l.split_whitespace().collect();
        // Container and virtual machine networks can't be reached from a phone.
        if f.len() > 3 && !["lo", "docker", "podman", "veth", "br-", "virbr", "cni"].iter().any(|p| f[1].starts_with(p)) {
            out.push(f[3].split('/').next().unwrap().to_string());
        }
    }
    out
}

fn app_file() -> PathBuf { folder().join("app-secret") }

fn app_link() {
    let secret: Key = random();
    let _ = fs::remove_file(app_file());
    fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(app_file())
        .and_then(|mut f| f.write_all(&secret)).expect("can save the secret");
    println!("{}", link(port(), &hostname(), &identity(), &addresses(), &secret));
}

fn main() {
    match std::env::args().nth(1).as_deref() {
        None => run(),
        Some("pair") => pair(),
        Some("app-link") => app_link(),
        Some("send") => send(),
        Some("enable") => enable(),
        Some("demo") => demo(),
        Some(_) => { eprintln!("usage: bubble-host [enable | pair | send <files>]"); std::process::exit(2) }
    }
}

fn run() {
    let (name, key) = (hostname(), identity());
    let desktop = Arc::new(Gnome::new(Box::new(remember)));
    // Put the screens back before going.
    let (d, mut signals) = (desktop.clone(), signal_hook::iterator::Signals::new([15, 2]).expect("can watch for signals"));
    thread::spawn(move || if signals.forever().next().is_some() { d.stop(); let _ = fs::remove_file(socket()); std::process::exit(0) });
    // Around logging in and out, the login screen's Bubble and the user's own overlap for a moment.
    let mut tries = 0;
    let server = loop {
        match Server::start(name.clone(), key, phones(), port(), desktop.clone()) {
            Ok(s) => break s,
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse && tries < 120 => { tries += 1; thread::sleep(Duration::from_millis(500)) }
            Err(e) => { eprintln!("can't listen on port {}: {e}", port()); std::process::exit(1) }
        }
    };
    server.accept_app(app_file());
    let path = socket();
    if UnixStream::connect(&path).is_err() { let _ = fs::remove_file(&path); } // left by a crash
    let control = UnixListener::bind(&path).expect("can open the control socket");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).expect("can protect the control socket");
    println!("ready on port {}", server.port);
    for mut c in control.incoming().flatten() {
        // "pair", or "send" and then paths, each ended by a zero byte.
        let _ = c.set_read_timeout(Some(Duration::from_secs(2)));
        let mut asked = Vec::new();
        if (&mut c).take(4 << 20).read_to_end(&mut asked).is_err() { continue }
        let mut parts = asked.split(|b| *b == 0).filter(|p| !p.is_empty());
        let answer = match parts.next() {
            Some(b"pair") => {
                let all = addresses();
                let code = TypedCode::new(&all);
                let secret = code.map_or_else(random, |c| c.key());
                server.invite_with(secret, LIFETIME);
                format!("{}\n{}", link(server.port, &name, &key, &all, &secret), code.map(|c| c.text()).unwrap_or_default())
            }
            // For the window: who is connected and which devices are known, a line each.
            Some(b"status") => {
                let now = desktop.client().map(|n| format!("connected\t{n}\n")).unwrap_or_default();
                now + &fs::read_to_string(folder().join("phones")).unwrap_or_default().lines().filter_map(|l| l.split_once(' ')).map(|(k, n)| format!("device\t{k}\t{n}\n")).collect::<String>()
            }
            Some(b"cancel") => { server.cancel_invite(); String::new() }
            Some(b"disconnect") => { server.end_session(); String::new() }
            Some(b"forget") => {
                let key = parts.next().unwrap_or_default();
                let keep: String = fs::read_to_string(folder().join("phones")).unwrap_or_default().lines()
                    .filter(|l| l.split(' ').next().unwrap_or_default().as_bytes() != key).map(|l| format!("{l}\n")).collect();
                let _ = fs::write(folder().join("phones"), keep);
                server.set_paired(phones());
                server.end_session();
                String::new()
            }
            Some(b"send") => desktop.send_files(&parts.map(|p| PathBuf::from(std::ffi::OsStr::from_bytes(p))).collect::<Vec<_>>()).join("\n"),
            _ => continue,
        };
        let _ = c.write_all(answer.as_bytes());
    }
}

fn ask(what: &[u8]) -> String {
    place::ask(what).unwrap_or_else(|_| {
        eprintln!("Bubble isn't running. Start it with: systemctl --user start bubble-host");
        std::process::exit(1)
    })
}

/// Everything sharing needs in this user's own settings; no administrator.
fn enable() {
    let home = PathBuf::from(std::env::var_os("HOME").expect("HOME is set"));
    let run = |p: &str, a: &[&str]| std::process::Command::new(p).args(a).output().map(|o| (o.status.success(), String::from_utf8_lossy(&o.stdout).trim().to_string())).unwrap_or_default();
    let (_, on) = run("gsettings", &["get", "org.gnome.shell", "enabled-extensions"]);
    if !on.contains("bubble@personal") {
        let list = if on.contains('\'') { on.replacen(']', ", 'bubble@personal']", 1) } else { "['bubble@personal']".into() };
        run("gsettings", &["set", "org.gnome.shell", "enabled-extensions", &list]);
    }
    let write = |f: PathBuf, text: &str, mode| { let _ = fs::create_dir_all(f.parent().unwrap()); let _ = fs::write(&f, text).and_then(|_| fs::set_permissions(&f, fs::Permissions::from_mode(mode))); };
    // at-spi2 2.56 can crash GNOME Shell when a screen goes away, if an app listens to accessibility events.
    write(home.join(".config/systemd/user/org.gnome.Shell@wayland.service.d/bubble-at-spi.conf"), "[Service]\nEnvironment=NO_AT_BRIDGE=1\n", 0o644);
    // In Files: right-click, Scripts, Send to iPhone.
    let me = std::env::current_exe().unwrap_or_else(|_| "bubble-host".into());
    write(home.join(".local/share/nautilus/scripts/Send to iPhone"), &format!("#!/bin/sh\nexec '{}' send \"$@\"\n", me.display()), 0o755);
    run("systemctl", &["--user", "daemon-reload"]);
    let ok = run("systemctl", &["--user", "enable", "--now", "bubble-host"]).0;
    if !ok { eprintln!("The service didn't start. See: journalctl --user -u bubble-host"); std::process::exit(1) }
    if !run("gnome-extensions", &["list", "--active"]).1.contains("bubble@personal") { println!("Log out and in once to finish.") }
}

fn send() {
    let here = std::env::current_dir().unwrap_or_default();
    let mut what = b"send\0".to_vec();
    for a in std::env::args_os().skip(2) { what.extend(here.join(a).as_os_str().as_bytes()); what.push(0) }
    let problems = ask(&what);
    if problems.is_empty() { return }
    eprintln!("{problems}");
    bubble_host::display::notify("Couldn't send to your iPhone", &problems); // when started from Files
    std::process::exit(1);
}

fn pair() {
    let answer = ask(b"pair");
    let (url, typed) = answer.split_once('\n').unwrap_or((&answer, ""));
    let code = qrcode::QrCode::with_error_correction_level(url, qrcode::EcLevel::L).expect("the link fits in a code");
    println!("\n{}\n", code.render::<qrcode::render::unicode::Dense1x2>()
        .dark_color(qrcode::render::unicode::Dense1x2::Dark).light_color(qrcode::render::unicode::Dense1x2::Light).build());
    println!("Scan this with Bubble on your iPhone. On another computer, type:\n\n    {typed}\n\nIt works once, for five minutes.");
}

/// Sends numbered blocks instead of video and echoes the pointer.
struct Demo { keyframe: Arc<AtomicBool>, camera: std::sync::Mutex<bubble_host::video::Assembler> }

impl Desktop for Demo {
    fn paired(&self, _: Key, name: &str) { println!("paired {name}") }
    fn began(&self, _: &Arc<Session>) { println!("began") }
    fn ended(&self, _: &Arc<Session>) { println!("ended") }
    fn received(&self, s: &Arc<Session>, m: Message) {
        println!("received {:.200}", format!("{m:?}"));
        if matches!(m, Message::RequestKeyframe {}) { self.keyframe.store(true, SeqCst) }
        if let Message::Start { request: r } = m {
            s.send(&Message::Started { width: r.width, height: r.height, scale: r.scale, codec: r.codec });
            s.send(&Message::CursorImage { png: vec![7; 200_000], width: 24.0, height: 24.0, hot_x: 1.0, hot_y: 2.0 });
            let (s, keyframe) = (Arc::downgrade(s), self.keyframe.clone());
            thread::spawn(move || for i in 0..2400u32 {
                thread::sleep(Duration::from_millis(8));
                let Some(s) = s.upgrade() else { return };
                let key = keyframe.swap(false, SeqCst) || i == 0;
                let n = if key { 400_000 } else { 42_000 };
                s.send_video((0..n).map(|b: u32| (b.wrapping_mul(13) ^ i) as u8).collect(), key, i);
            });
        }
    }
    fn media(&self, s: &Arc<Session>, p: Vec<u8>) {
        match p[0] {
            // Sound comes straight back, for measuring.
            AUDIO => if let Some((now, ..)) = read_audio(&p) { s.send_sound(now.to_vec()) },
            GAMEPAD => println!("gamepad {:?}", read_gamepad(&p)),
            _ => for f in self.camera.lock().unwrap().receive(&p) { println!("camera {} {} bytes, sum {}", f.id, f.data.len(), f.data.iter().map(|b| *b as u64).sum::<u64>()) },
        }
    }
    fn moved(&self, s: &Arc<Session>, step: Step) { s.applied(step); s.send_cursor(step.dx, step.dy, true) }
}

fn demo() {
    let key: Key = random();
    let d = Arc::new(Demo { keyframe: Default::default(), camera: std::sync::Mutex::new(bubble_host::video::Assembler::new(bubble_host::video::CAMERA)) });
    let s = Server::start("Demo Linux".into(), key, HashSet::new(), 47613, d.clone()).expect("can listen");
    let at = [std::env::args().nth(2).unwrap_or("127.0.0.1".into())];
    let code = TypedCode::new(&at).expect("an IPv4 address");
    s.invite_with(code.key(), LIFETIME);
    println!("INVITE {}", link(s.port, "Demo Linux", &key, &at, &code.key()));
    println!("CODE {}", code.text());
    loop { thread::sleep(Duration::from_secs(60)) }
}
