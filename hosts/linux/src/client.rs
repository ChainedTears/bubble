//! The connecting side: finds, pairs with and talks to another computer.
//! Mirrors ClientSession.swift.
use crate::{audio, code::TypedCode, media::{Direction, Opener, Sealer}, messages::*, noise, server::{frame, write_message, Key, Reader}, video};
use base64::{engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD as URL}, Engine};
use serde::{Deserialize, Serialize};
use snow::TransportState;
use std::{
    io::{self, Write}, net::{Shutdown, TcpStream, ToSocketAddrs, UdpSocket},
    sync::{atomic::{AtomicBool, Ordering::SeqCst}, mpsc::channel, Arc, Mutex}, thread, time::{Duration, Instant},
};

/// What a code holds.
#[derive(Clone, Debug, PartialEq)]
pub struct Invite { pub name: String, pub system: String, pub addresses: Vec<String>, pub port: u16, pub key: Key, pub secret: Key }

impl Invite {
    pub fn parse(link: &str) -> Option<Self> {
        let query = link.trim().strip_prefix("bubble://pair?")?;
        let value = |n: &str| query.split('&').find_map(|p| p.strip_prefix(n)?.strip_prefix('=')).map(unescape);
        let key = |n: &str| URL.decode(value(n)?).ok()?.try_into().ok();
        let (name, addresses) = (value("n")?, value("a")?.split(',').filter(|a| !a.is_empty()).map(String::from).collect::<Vec<_>>());
        if name.is_empty() || addresses.is_empty() { return None }
        Some(Self { name, system: value("s")?, addresses, port: value("p")?.parse().ok()?, key: key("k")?, secret: key("x")? })
    }
}

fn unescape(s: &str) -> String {
    let (b, mut out, mut i) = (s.as_bytes(), Vec::new(), 0);
    while i < b.len() {
        match (b[i], b.get(i + 1..i + 3).and_then(|h| u8::from_str_radix(std::str::from_utf8(h).ok()?, 16).ok())) {
            (b'%', Some(v)) => { out.push(v); i += 3 }
            (c, _) => { out.push(c); i += 1 }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// A paired computer.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Computer { pub name: String, pub system: String, pub addresses: Vec<String>, pub port: u16, pub key: String }

impl Computer {
    pub fn new(i: &Invite) -> Self { Self { name: i.name.clone(), system: i.system.clone(), addresses: i.addresses.clone(), port: i.port, key: STANDARD.encode(i.key) } }
    fn raw(&self) -> Option<Key> { STANDARD.decode(&self.key).ok()?.try_into().ok() }
    /// Whether anything listens there.
    pub fn answers(&self) -> bool { { let p = self.port; race(&self.addresses, move |a| dial(&a, p, 3)).is_some() } }
    pub fn connect(&self, identity: &Key, name: &str) -> io::Result<Arc<Client>> {
        Client::connect(&self.addresses, self.port, &self.raw().ok_or(io::ErrorKind::InvalidData)?, None, identity, name)
    }
}

fn dial(address: &str, port: u16, seconds: u64) -> io::Result<TcpStream> {
    let mut last = io::ErrorKind::NotFound.into();
    for a in (address, port).to_socket_addrs()? {
        match TcpStream::connect_timeout(&a, Duration::from_secs(seconds)) { Ok(c) => return Ok(c), Err(e) => last = e }
    }
    Err(last)
}

/// Tries every address at once; the first that works wins, and nobody waits for the rest.
fn race<T: Send + 'static>(addresses: &[String], f: impl Fn(String) -> io::Result<T> + Send + Sync + 'static) -> Option<T> {
    let ((tx, rx), f) = (channel(), Arc::new(f));
    for a in addresses { let (tx, a, f) = (tx.clone(), a.clone(), f.clone()); thread::spawn(move || { if let Ok(v) = f(a) { let _ = tx.send(v); } }); }
    drop(tx);
    rx.recv().ok()
}

/// Asks the computer that shows this code who it is. The answer proves
/// nothing until `pair` has used the invite, which takes the code on both sides.
pub fn find(code: &TypedCode, port: u16) -> Option<Invite> {
    let key = code.key();
    let i = race(&code.addresses(), move |a| {
        let mut c = dial(&a, port, 5)?;
        c.set_read_timeout(Some(Duration::from_secs(5)))?;
        c.write_all(b"BBL1\x03")?;
        let body = frame(&mut c, 2048).ok_or(io::ErrorKind::ConnectionRefused)?;
        serde_json::from_slice::<Introduction>(&body).map_err(io::Error::other)
    })?;
    Some(Invite { name: i.name, system: i.system, addresses: code.addresses(), port, key: i.key.try_into().ok()?, secret: key })
}

/// Uses up an invite. From then on connecting needs no code.
pub fn pair(i: &Invite, identity: &Key, name: &str) -> io::Result<()> {
    let c = Client::connect(&i.addresses, i.port, &i.key, Some(&i.secret), identity, name)?;
    let mut reader = c.reader.lock().unwrap().take().expect("a new connection");
    c.send(&Message::Ping { id: 0 });
    let answer = reader.next(&c.noise);
    c.close();
    if matches!(answer, Some(Message::Pong { .. })) { Ok(()) } else { Err(io::ErrorKind::ConnectionRefused.into()) }
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct CursorAt { pub x: f64, pub y: f64, pub applied_x: f64, pub applied_y: f64, pub visible: bool }

pub enum Event { Message(Message), Frame(video::Frame), Cursor(CursorAt), /** Opus frames in order, None for each one lost. */ Sound(Vec<Option<Vec<u8>>>), Closed }

pub struct Client {
    stream: Mutex<TcpStream>,
    noise: Mutex<TransportState>,
    reader: Mutex<Option<Reader>>,
    udp: UdpSocket,
    sealer: Mutex<Sealer>,
    opener: Mutex<Option<Opener>>,
    totals: Mutex<PointerTotals>,
    voice: Mutex<(u32, Vec<u8>)>,
    refresh: AtomicBool,
    closed: AtomicBool,
}

impl Client {
    pub fn connect(addresses: &[String], port: u16, host: &Key, secret: Option<&Key>, identity: &Key, name: &str) -> io::Result<Arc<Self>> {
        let (host, secret, identity, name) = (*host, secret.copied(), *identity, name.to_string());
        race(addresses, move |a| Self::shake(&a, port, &host, secret.as_ref(), &identity, &name)).ok_or_else(|| io::ErrorKind::ConnectionRefused.into())
    }

    fn shake(address: &str, port: u16, host: &Key, secret: Option<&Key>, identity: &Key, name: &str) -> io::Result<Arc<Self>> {
        let bad = |_| io::Error::from(io::ErrorKind::InvalidData);
        let mut c = dial(address, port, 5)?;
        c.set_nodelay(true)?;
        c.set_read_timeout(Some(Duration::from_secs(5)))?;
        let s = socket2::SockRef::from(&c);
        s.set_tcp_keepalive(&socket2::TcpKeepalive::new().with_time(Duration::from_secs(5)).with_interval(Duration::from_secs(2)).with_retries(3))?;
        let mut h = noise::client(identity, host, secret).map_err(bad)?;
        let mut buf = vec![0; 65535];
        let n = h.write_message(&serde_json::to_vec(&Hello { name: name.into() })?, &mut buf).map_err(bad)?;
        c.write_all(&[b"BBL1", &[secret.is_some() as u8][..], &(n as u16).to_le_bytes(), &buf[..n]].concat())?;
        let m2 = frame(&mut c, 65535).ok_or(io::ErrorKind::ConnectionRefused)?;
        let n = h.read_message(&m2, &mut buf).map_err(bad)?;
        let w: Welcomed = serde_json::from_slice(&buf[..n])?;
        let key: Key = w.media_key.try_into().map_err(|_| io::ErrorKind::InvalidData)?;
        c.set_read_timeout(None)?;
        c.set_write_timeout(Some(Duration::from_secs(5)))?;
        let to = c.peer_addr()?;
        let udp = UdpSocket::bind(if to.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" })?;
        let _ = socket2::SockRef::from(&udp).set_recv_buffer_size(4 << 20);
        udp.connect(to)?;
        udp.set_read_timeout(Some(Duration::from_millis(50)))?;
        Ok(Arc::new(Self {
            reader: Mutex::new(Some(Reader::new(c.try_clone()?))), stream: Mutex::new(c), noise: Mutex::new(h.into_transport_mode().map_err(bad)?), udp,
            sealer: Mutex::new(Sealer::new(w.session, &key, Direction::ClientToHost)), opener: Mutex::new(Some(Opener::new(w.session, &key, Direction::HostToClient))),
            totals: Default::default(), voice: Default::default(), refresh: AtomicBool::new(false), closed: AtomicBool::new(false),
        }))
    }

    /// Events come from two threads, one for messages and one for media.
    pub fn start(self: &Arc<Self>, request: StreamRequest, on: impl Fn(Event) + Send + Sync + 'static) {
        let on = Arc::new(on);
        let mut reader = self.reader.lock().unwrap().take().expect("started once");
        let mut opener = self.opener.lock().unwrap().take().expect("started once");
        let (me, tell) = (self.clone(), on.clone());
        thread::spawn(move || {
            while let Some(m) = reader.next(&me.noise) {
                match m { Message::Ping { id } => me.send(&Message::Pong { id }), Message::Bye {} => break, m => tell(Event::Message(m)) }
            }
            me.close();
            tell(Event::Closed);
        });
        self.send(&Message::Start { request });
        let me = self.clone();
        thread::spawn(move || {
            let (mut buf, mut video, mut hearing) = ([0; 2048], video::Assembler::new(video::KIND), audio::Order::default());
            let (mut cursor, mut hello, mut asked) = (0, None::<Instant>, None::<Instant>);
            let due = |t: &mut Option<Instant>, ms| { let d = t.is_none_or(|t| t.elapsed() >= Duration::from_millis(ms)); if d { *t = Some(Instant::now()) } d };
            while !me.closed.load(SeqCst) {
                // Tells the host where to send video, and keeps NATs open.
                if due(&mut hello, 250) { me.send_media(&[4]) }
                if (video.needs_keyframe || me.refresh.load(SeqCst)) && due(&mut asked, 200) { me.refresh.store(false, SeqCst); me.send(&Message::RequestKeyframe {}) }
                let n = match me.udp.recv(&mut buf) {
                    Ok(n) => n,
                    Err(e) => { if !matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) { thread::sleep(Duration::from_millis(50)) } continue }
                };
                let Ok(p) = opener.open(&buf[..n]) else { continue };
                match p.first() {
                    Some(&video::KIND) => for f in video.receive(&p) { on(Event::Frame(f)) },
                    Some(&AUDIO) => { let s = hearing.receive(&p); if !s.is_empty() { on(Event::Sound(s)) } }
                    Some(&CURSOR) => if let Some((c, n)) = read_cursor(&p).filter(|c| c.1 > cursor) { cursor = n; on(Event::Cursor(c)) },
                    _ => {}
                }
            }
        });
    }

    pub fn send(&self, m: &Message) {
        if !write_message(&mut self.stream.lock().unwrap(), &self.noise, m) { self.close() }
    }
    /// The picture broke; a whole one is needed.
    pub fn ask_for_keyframe(&self) { self.refresh.store(true, SeqCst) }

    fn send_media(&self, payload: &[u8]) { let p = self.sealer.lock().unwrap().seal(payload); let _ = self.udp.send(&p); }

    /// Steps in the other desktop's own points.
    pub fn step(&self, s: Step) {
        let mut t = self.totals.lock().unwrap();
        t.x += s.dx; t.y += s.dy; t.scroll_x += s.scroll_x; t.scroll_y += s.scroll_y; t.sequence += 1;
        self.send_media(&pointer(&t));
    }
    /// Moves to a place there, making up whatever distance is left.
    pub fn point(&self, from: &CursorAt, x: f64, y: f64) {
        let t = *self.totals.lock().unwrap();
        let (dx, dy) = (x - (from.x + t.x - from.applied_x), y - (from.y + t.y - from.applied_y));
        if dx.abs() > 0.01 || dy.abs() > 0.01 { self.step(Step { dx, dy, ..Default::default() }) }
    }
    pub fn button(&self, button: Button, down: bool, clicks: i64) {
        let at = { let mut t = self.totals.lock().unwrap(); t.sequence += 1; *t };
        self.send(&Message::Button { button, down, clicks, at });
    }
    /// One Opus frame from the microphone.
    pub fn speak(&self, opus: Vec<u8>) {
        let mut v = self.voice.lock().unwrap();
        self.send_media(&audio(&opus, &v.1, v.0));
        *v = (v.0.wrapping_add(1), opus);
    }

    pub fn end(&self) { self.send(&Message::Bye {}); self.close() }
    fn close(&self) { self.closed.store(true, SeqCst); if let Ok(s) = self.stream.try_lock() { let _ = s.shutdown(Shutdown::Both); } }
}

impl Drop for Client { fn drop(&mut self) { self.close() } }

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Welcomed { session: u32, #[serde(deserialize_with = "from_base64")] media_key: Vec<u8> }

#[cfg(test)]
mod tests {
    use super::*;
    use crate::server::{random, Desktop, Server, Session};
    use std::collections::HashSet;

    #[derive(Default)]
    struct Fake { log: Mutex<Vec<String>>, at: Mutex<(f64, f64)> }
    impl Desktop for Fake {
        fn paired(&self, _: Key, name: &str) { self.log.lock().unwrap().push(format!("paired {name}")) }
        fn began(&self, _: &Arc<Session>) { self.log.lock().unwrap().push("began".into()) }
        fn ended(&self, _: &Arc<Session>) { self.log.lock().unwrap().push("ended".into()) }
        fn received(&self, s: &Arc<Session>, m: Message) {
            match m {
                Message::Start { request: r } => {
                    s.send(&Message::Started { width: r.width, height: r.height, scale: r.scale, codec: r.codec });
                    let s = s.clone();
                    thread::spawn(move || for i in 0..40u32 { thread::sleep(Duration::from_millis(15)); s.send_video(vec![i as u8; 30_000], i % 20 == 0, i); });
                }
                Message::RequestKeyframe {} => {}
                m => self.log.lock().unwrap().push(format!("{m:?}")),
            }
        }
        fn media(&self, s: &Arc<Session>, p: Vec<u8>) { if let Some((now, ..)) = read_audio(&p) { s.send_sound(now.to_vec()) } }
        fn moved(&self, s: &Arc<Session>, step: Step) {
            let mut a = self.at.lock().unwrap();
            *a = ((a.0 + step.dx).clamp(0.0, 799.0), (a.1 + step.dy).clamp(0.0, 599.0));
            s.applied(step);
            s.send_cursor(a.0, a.1, true);
        }
    }

    fn eventually(what: &str, f: impl Fn() -> bool) {
        for _ in 0..500 { if f() { return } thread::sleep(Duration::from_millis(10)) }
        panic!("never: {what}");
    }

    #[test]
    fn pairs_by_typed_code_then_connects() {
        let (host, me, fake) = (random(), random(), Arc::new(Fake::default()));
        let s = Server::start("Test PC".into(), host, HashSet::new(), 0, fake.clone()).unwrap();
        let shown = TypedCode::new(&["127.0.0.1".into()]).unwrap();
        assert_eq!(find(&shown, s.port), None, "nobody answers unless a code is showing");
        s.invite_with(shown.key(), Duration::from_secs(60));
        let i = find(&TypedCode::parse(&shown.text()).unwrap(), s.port).unwrap();
        assert_eq!((i.name.as_str(), i.system.as_str(), i.key), ("Test PC", "linux", noise::public(&host)));
        let c = Computer::new(&i);
        assert!(c.connect(&me, "Desk").is_err(), "not paired yet");
        pair(&i, &me, "Desk").unwrap();
        assert_eq!(*fake.log.lock().unwrap(), ["paired Desk"], "introduced without a session");
        assert!(pair(&i, &random(), "Other").is_err(), "a code works once");

        assert!(c.answers());
        let k = c.connect(&me, "Desk").unwrap();
        let seen = Arc::new(Mutex::new((Vec::new(), 0, CursorAt::default(), 0)));
        let to = seen.clone();
        k.start(StreamRequest { width: 800, height: 600, scale: 1.0, frame_rate: 60, bitrate: 10_000_000, codec: Codec::Hevc }, move |e| {
            let mut s = to.lock().unwrap();
            match e { Event::Message(m) => s.0.push(m), Event::Frame(f) => { assert_eq!(f.data.len(), 30_000); s.1 += 1 } Event::Cursor(c) => s.2 = c, Event::Sound(o) => s.3 += o.len(), Event::Closed => {} }
        });
        eventually("started", || matches!(seen.lock().unwrap().0.first(), Some(Message::Started { width: 800, .. })));
        k.point(&seen.lock().unwrap().2.clone(), 300.0, 200.0);
        eventually("the pointer arrives", || { let c = seen.lock().unwrap().2; (c.x, c.y) == (300.0, 200.0) });
        k.point(&seen.lock().unwrap().2.clone(), 5000.0, 200.0); // beyond the edge
        eventually("the edge", || seen.lock().unwrap().2.x == 799.0);
        k.point(&seen.lock().unwrap().2.clone(), 10.0, 20.0);
        eventually("no drift", || { let c = seen.lock().unwrap().2; (c.x, c.y) == (10.0, 20.0) });
        k.button(Button::Left, true, 1);
        k.send(&Message::Key { usage: 4, down: true });
        for i in 0..20u8 { k.speak(vec![i; 40]); thread::sleep(Duration::from_millis(2)) }
        eventually("frames and sound", || { let s = seen.lock().unwrap(); s.1 >= 30 && s.3 >= 18 });
        k.end();
        eventually("ended", || fake.log.lock().unwrap().last().is_some_and(|l| l == "ended"));
        let log = fake.log.lock().unwrap().join(" ");
        assert!(log.contains("began Button { button: Left") && log.contains("Key { usage: 4, down: true }"), "{log}");
    }

    #[test]
    fn reads_links() {
        let i = Invite::parse("bubble://pair?n=Ann%E2%80%99s%20Mac&s=mac&a=mac.local,10.0.0.2&p=47600&k=AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE&x=AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI").unwrap();
        assert_eq!((i.name.as_str(), i.addresses.len(), i.port, i.key, i.secret), ("Ann’s Mac", 2, 47600, [1; 32], [2; 32]));
        assert_eq!(Invite::parse("https://example.com"), None);
    }
}
