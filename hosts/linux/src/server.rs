//! Accepts paired phones, one session at a time; a new one replaces the old.
//! The wire format is described in ControlChannel.swift and HostServer.swift.
use crate::{media::{Direction, Opener, Sealer}, messages::*, noise, udp::{Path, Udp}, video};
use snow::TransportState;
use std::{
    collections::HashSet,
    fs,
    io::{self, Read, Write},
    net::{Shutdown, TcpListener, TcpStream},
    path::PathBuf,
    sync::{atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering::SeqCst}, mpsc::{sync_channel, Receiver, SyncSender}, Arc, Mutex},
    thread,
    time::{Duration, Instant},
};

const PART: usize = 65535 - 16 - 1;
const LARGEST: usize = 24 << 20;
const MAX_WAITING: usize = 16;

pub type Key = [u8; 32];

/// Never called with the server's locks held, except `moved`, whose order
/// against clicks is the point.
pub trait Desktop: Send + Sync {
    fn paired(&self, key: Key, name: &str);
    /// The service is ending.
    fn stop(&self) {}
    fn began(&self, session: &Arc<Session>);
    fn ended(&self, session: &Arc<Session>);
    fn received(&self, session: &Arc<Session>, message: Message);
    fn moved(&self, session: &Arc<Session>, step: Step);
    /// Microphone, camera and gamepad payloads.
    fn media(&self, _session: &Arc<Session>, _payload: Vec<u8>) {}
}

struct State {
    paired: HashSet<Key>,
    invite: Option<(Key, Instant)>,
    app_file: Option<PathBuf>,
    active: Option<Arc<Session>>,
}

pub struct Server {
    name: String,
    identity: Key,
    udp: Arc<Udp>,
    state: Mutex<State>,
    waiting: AtomicUsize,
    desktop: Arc<dyn Desktop>,
    pub port: u16,
}

pub fn random<const N: usize>() -> [u8; N] {
    let mut b = [0; N];
    getrandom::fill(&mut b).expect("the system has randomness");
    b
}

impl Server {
    /// Media uses the same port number, so a client needs to know only one.
    pub fn start(name: String, identity: Key, paired: HashSet<Key>, port: u16, desktop: Arc<dyn Desktop>) -> io::Result<Arc<Self>> {
        let tcp = TcpListener::bind(("::", port))?;
        let port = tcp.local_addr()?.port();
        let udp = Arc::new(Udp::bind(port)?);
        let me = Arc::new(Self {
            name, identity, udp, desktop, port, waiting: AtomicUsize::new(0),
            state: Mutex::new(State { paired, invite: None, app_file: None, active: None }),
        });
        let s = me.clone();
        thread::spawn(move || for c in tcp.incoming() {
            match c {
                Ok(c) if s.waiting.load(SeqCst) < MAX_WAITING => {
                    s.waiting.fetch_add(1, SeqCst);
                    let s = s.clone();
                    thread::spawn(move || s.serve(c));
                }
                Ok(_) => {}
                Err(_) => thread::sleep(Duration::from_millis(100)), // out of files, say
            }
        });
        let s = me.clone();
        thread::spawn(move || s.receive_media());
        Ok(me)
    }

    /// A new secret for one phone. Replaces any earlier one.
    pub fn invite(&self, lifetime: Duration) -> Key { let k = random(); self.invite_with(k, lifetime); k }
    /// With the key of a `TypedCode`, or any other secret.
    pub fn invite_with(&self, secret: Key, lifetime: Duration) {
        self.state.lock().unwrap().invite = Some((secret, Instant::now() + lifetime));
    }
    pub fn cancel_invite(&self) { self.state.lock().unwrap().invite = None }
    /// Where the secret built into one copy of the phone app is kept. The first
    /// phone to use it is remembered and the file is deleted.
    pub fn accept_app(&self, file: PathBuf) { self.state.lock().unwrap().app_file = Some(file) }
    pub fn set_paired(&self, keys: HashSet<Key>) { self.state.lock().unwrap().paired = keys }
    pub fn end_session(&self) {
        let s = self.state.lock().unwrap().active.clone();
        if let Some(s) = s { s.send(&Message::Bye {}); s.close() }
    }

    fn built_in(&self) -> Option<Key> { app_secret(self.state.lock().unwrap().app_file.as_ref()?) }

    fn secret(&self) -> Option<Key> {
        let mut s = self.state.lock().unwrap();
        if s.invite.is_some_and(|i| i.1 <= Instant::now()) { s.invite = None }
        s.invite.map(|i| i.0)
    }

    fn serve(self: Arc<Self>, c: TcpStream) {
        // Counted until it proves itself, or fails to.
        let proven = AtomicBool::new(false);
        let done = |s: &Self| if !proven.swap(true, SeqCst) { s.waiting.fetch_sub(1, SeqCst); };
        // Whoever stalls is cut off, however slowly it sends.
        let guard = c.try_clone().map(|c| {
            let ok = Arc::new(AtomicBool::new(false));
            let flag = ok.clone();
            thread::spawn(move || {
                thread::sleep(Duration::from_secs(8));
                if !flag.load(SeqCst) { let _ = c.shutdown(Shutdown::Both); }
            });
            ok
        });
        let end = c.try_clone();
        if let Ok(ok) = guard {
            if let Some((session, key, secret, mut reader)) = self.greet(c) {
                if let Some(first) = reader.next(&session.noise) {
                    ok.store(true, SeqCst);
                    done(&self);
                    // Only being introduced: whoever is connected now stays so.
                    if let (Some(s), Message::Ping { id }) = (secret, &first) {
                        if self.admit(key, s) {
                            self.desktop.paired(key, &session.client);
                            session.send(&Message::Pong { id: *id });
                            let _ = reader.next(&session.noise); // until it has read that
                        }
                        session.close();
                    } else if self.accept(&session, key, secret) {
                        let mut next = Some(first);
                        while let Some(m) = next {
                            if !self.handle(&session, m) { break }
                            next = reader.next(&session.noise);
                        }
                        session.close();
                        let mut s = self.state.lock().unwrap();
                        if s.active.as_ref().is_some_and(|a| Arc::ptr_eq(a, &session)) { s.active = None }
                        drop(s);
                        self.desktop.ended(&session);
                    }
                }
            }
            ok.store(true, SeqCst);
        }
        // The copy above would otherwise keep a refused caller waiting.
        if let Ok(c) = end { let _ = c.shutdown(Shutdown::Both); }
        done(&self);
    }

    fn greet(&self, mut c: TcpStream) -> Option<(Arc<Session>, Key, Option<Key>, Reader)> {
        c.set_nodelay(true).ok()?;
        let s = socket2::SockRef::from(&c);
        s.set_tcp_keepalive(&socket2::TcpKeepalive::new().with_time(Duration::from_secs(5))
            .with_interval(Duration::from_secs(2)).with_retries(3)).ok()?;
        c.set_write_timeout(Some(Duration::from_secs(5))).ok()?;
        let mut head = [0; 5];
        c.read_exact(&mut head).ok()?;
        if &head[..4] != b"BBL1" || head[4] > 3 { return None }
        if head[4] == 3 {
            // Someone with the typed code asks who this is. Answered only while a code shows.
            self.secret()?;
            let body = serde_json::to_vec(&Introduction { name: self.name.clone(), system: "linux".into(), key: crate::noise::public(&self.identity).to_vec() }).ok()?;
            let _ = c.write_all(&[&(body.len() as u16).to_le_bytes()[..], &body].concat());
            return None;
        }
        let secret = match head[4] {
            // A link made ahead of time works like a code whenever no code is showing.
            1 => Some(self.secret().or_else(|| self.built_in())?),
            2 => Some(self.built_in()?),
            _ => None,
        };
        let m1 = frame(&mut c, 1024)?;
        let mut h = noise::host(&self.identity, secret.as_ref()).ok()?;
        let mut buf = vec![0; 65535];
        let n = h.read_message(&m1, &mut buf).ok()?;
        let hello: Hello = serde_json::from_slice(&buf[..n]).ok()?;
        let key: Key = h.get_remote_static()?.try_into().ok()?;
        if secret.is_none() && !self.state.lock().unwrap().paired.contains(&key) { return None }
        let (id, media_key) = (u32::from_le_bytes(random()).max(1), random::<32>());
        let body = serde_json::to_vec(&Welcome { name: &self.name, session: id, media_key: media_key.to_vec() }).ok()?;
        let n = h.write_message(&body, &mut buf).ok()?;
        c.write_all(&[&(n as u16).to_le_bytes(), &buf[..n]].concat()).ok()?;
        let reader = Reader::new(c.try_clone().ok()?);
        let session = Session::new(id, &media_key, hello.name.chars().take(100).collect(), c, h.into_transport_mode().ok()?, self.udp.clone());
        Some((session, key, secret, reader))
    }

    /// Uses up the secret. Refused if it was used or replaced meanwhile.
    fn admit(&self, key: Key, secret: Key) -> bool {
        let mut s = self.state.lock().unwrap();
        if s.invite.map(|i| i.0) == Some(secret) { s.invite = None }
        else if !s.app_file.as_ref().is_some_and(|f| app_secret(f) == Some(secret) && fs::remove_file(f).is_ok()) { return false }
        s.paired.insert(key);
        true
    }

    /// Only the first message proves the phone holds its key (and, when
    /// pairing, saw the code). Until then nothing is stored or started.
    fn accept(&self, session: &Arc<Session>, key: Key, secret: Option<Key>) -> bool {
        if secret.is_some_and(|k| !self.admit(key, k)) { return false }
        let old = self.state.lock().unwrap().active.replace(session.clone());
        if let Some(old) = old { old.close() }
        if secret.is_some() { self.desktop.paired(key, &session.client) }
        self.desktop.began(session);
        true
    }

    fn handle(&self, s: &Arc<Session>, m: Message) -> bool {
        match m {
            Message::Ping { id } => s.send(&Message::Pong { id }),
            Message::Bye {} => return false,
            m => {
                if let Message::Button { at, .. } = &m { self.advance(s, *at) } // so the click lands where the finger was
                self.desktop.received(s, m);
            }
        }
        true
    }

    fn advance(&self, s: &Arc<Session>, t: PointerTotals) {
        let mut p = s.pointer.lock().unwrap();
        if let Some(step) = p.advance(t) { self.desktop.moved(s, step) }
    }

    fn receive_media(&self) {
        let mut buf = [0; 2048];
        loop {
            let (n, from) = match self.udp.receive(&mut buf) {
                Ok(x) => x,
                // A phone that went away shows up here as an error; carry on.
                Err(_) => { thread::sleep(Duration::from_millis(5)); continue }
            };
            let Some(s) = self.state.lock().unwrap().active.clone() else { continue };
            // Whoever holds the session key is the phone, whatever its address is now.
            let Ok(p) = s.opener.lock().unwrap().open(&buf[..n]) else { continue };
            *s.peer.lock().unwrap() = Some(from);
            if let Some(t) = read_pointer(&p) { self.advance(&s, t) }
            else if matches!(p.first(), Some(&(AUDIO | GAMEPAD | video::CAMERA))) { self.desktop.media(&s, p) }
        }
    }
}

pub(crate) fn frame(c: &mut impl Read, limit: usize) -> Option<Vec<u8>> {
    let mut n = [0; 2];
    c.read_exact(&mut n).ok()?;
    let n = u16::from_le_bytes(n) as usize;
    if n == 0 || n > limit { return None }
    let mut d = vec![0; n];
    c.read_exact(&mut d).ok()?;
    Some(d)
}

/// Sealed and cut into parts. False if the connection is broken.
pub(crate) fn write_message(w: &mut TcpStream, noise: &Mutex<TransportState>, m: &Message) -> bool {
    let Ok(json) = serde_json::to_vec(m) else { return true };
    let (mut wire, mut buf) = (Vec::with_capacity(json.len() + 64), vec![0; 65535]);
    let count = json.len().div_ceil(PART);
    for (i, chunk) in json.chunks(PART).enumerate() {
        let part = [&[(i + 1 < count) as u8][..], chunk].concat();
        let Ok(n) = noise.lock().unwrap().write_message(&part, &mut buf) else { return false };
        wire.extend((n as u16).to_le_bytes());
        wire.extend(&buf[..n]);
    }
    w.write_all(&wire).is_ok()
}

pub(crate) struct Reader { stream: TcpStream, partial: Vec<u8> }

impl Reader {
    pub fn new(stream: TcpStream) -> Self { Self { stream, partial: Vec::new() } }

    pub fn next(&mut self, noise: &Mutex<TransportState>) -> Option<Message> {
        loop {
            let sealed = frame(&mut self.stream, 65535)?;
            let mut plain = vec![0; sealed.len()];
            let n = noise.lock().unwrap().read_message(&sealed, &mut plain).ok()?;
            let more = *plain[..n].first()?;
            self.partial.extend(&plain[1..n]);
            if self.partial.len() > LARGEST { return None }
            if more != 0 { continue }
            let whole = std::mem::take(&mut self.partial);
            // An unknown message from a newer version is skipped, not fatal.
            if let Ok(m) = serde_json::from_slice(&whole) { return Some(m) }
        }
    }
}

pub struct Session {
    pub client: String,
    writer: Mutex<TcpStream>,
    noise: Mutex<TransportState>,
    udp: Arc<Udp>,
    peer: Mutex<Option<Path>>,
    sealer: Mutex<Sealer>,
    opener: Mutex<Opener>,
    pointer: Mutex<PointerTracker>,
    applied: Mutex<PointerTotals>,
    frames: SyncSender<(Vec<u8>, bool, u32)>,
    cursors: AtomicU32,
    sound: Mutex<(u32, Vec<u8>)>,
    closed: AtomicBool,
}

impl Session {
    fn new(id: u32, key: &Key, client: String, stream: TcpStream, noise: TransportState, udp: Arc<Udp>) -> Arc<Self> {
        let (tx, rx) = sync_channel(8);
        let s = Arc::new(Self {
            client, writer: Mutex::new(stream), noise: Mutex::new(noise), udp, peer: Mutex::new(None),
            sealer: Mutex::new(Sealer::new(id, key, Direction::HostToClient)),
            opener: Mutex::new(Opener::new(id, key, Direction::ClientToHost)),
            pointer: Default::default(), applied: Default::default(), frames: tx, cursors: AtomicU32::new(0), sound: Default::default(), closed: AtomicBool::new(false),
        });
        let weak = Arc::downgrade(&s);
        thread::spawn(move || pace(weak, rx));
        s
    }

    pub fn send(&self, m: &Message) {
        let mut w = self.writer.lock().unwrap(); // held throughout, so messages stay in order
        if !write_message(&mut w, &self.noise, m) { self.shut(&w) }
    }

    fn shut(&self, w: &TcpStream) {
        self.closed.store(true, SeqCst);
        let _ = w.shutdown(Shutdown::Both);
    }
    /// The reading thread notices and reports the end.
    pub fn close(&self) { self.shut(&self.writer.lock().unwrap()) }
    pub fn is_closed(&self) -> bool { self.closed.load(SeqCst) }

    /// False if the frame was dropped because the network is behind; the
    /// encoder should then be asked for a keyframe.
    pub fn send_video(&self, data: Vec<u8>, keyframe: bool, capture_ms: u32) -> bool {
        if data.is_empty() || data.len() > video::MAX_FRAME { return false }
        self.frames.try_send((data, keyframe, capture_ms)).is_ok()
    }

    /// Call from `Desktop::moved` with the step's position, or on its own.
    pub fn send_cursor(&self, x: f64, y: f64, visible: bool) {
        let applied = *self.applied.lock().unwrap();
        let n = self.cursors.fetch_add(1, SeqCst) + 1;
        self.send_media(&cursor(x as f32, y as f32, &applied, visible, n));
    }
    /// One Opus frame of the computer's sound.
    pub fn send_sound(&self, opus: Vec<u8>) {
        let mut s = self.sound.lock().unwrap();
        self.send_media(&audio(&opus, &s.1, s.0));
        *s = (s.0.wrapping_add(1), opus);
    }
    /// Adds a step to what the cursor position is known to include.
    pub fn applied(&self, s: Step) {
        let mut a = self.applied.lock().unwrap();
        a.x += s.dx;
        a.y += s.dy;
    }

    fn send_media(&self, payload: &[u8]) {
        let Some(to) = *self.peer.lock().unwrap() else { return };
        let packet = self.sealer.lock().unwrap().seal(payload);
        let _ = self.udp.send(&packet, &to);
    }
}

/// A frame sent all at once overflows buffers along the way, so packets go out
/// in small groups. BUBBLE_PACE=<packets>,<microseconds> is for experiments.
fn pace(s: std::sync::Weak<Session>, rx: Receiver<(Vec<u8>, bool, u32)>) {
    let set: Vec<u64> = std::env::var("BUBBLE_PACE").unwrap_or_default().split(',').filter_map(|v| v.parse().ok()).collect();
    let (group_size, gap) = if let [n, us] = set[..] { (n.max(1) as usize, us) } else { (24, 500) };
    let mut id = 0u32;
    while let Ok((data, key, ms)) = rx.recv() {
        let packets = video::split(&data, id, key, ms, 0.15);
        id = id.wrapping_add(1);
        for (i, group) in packets.chunks(group_size).enumerate() {
            if i > 0 { thread::sleep(Duration::from_micros(gap)) }
            let Some(s) = s.upgrade() else { return };
            if s.is_closed() { return }
            for p in group { s.send_media(p) }
        }
    }
}

/// Unused, it stops working after a week.
fn app_secret(f: &PathBuf) -> Option<Key> {
    let age = fs::metadata(f).ok()?.modified().ok()?.elapsed().ok()?;
    if age > Duration::from_secs(7 * 86400) { return None }
    fs::read(f).ok()?.try_into().ok()
}
