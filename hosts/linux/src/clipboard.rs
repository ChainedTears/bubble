//! The desktop's clipboard, through the remote desktop session that GNOME
//! already gives Bubble. Text and pictures only.
use crate::messages::Message;
use std::{collections::HashMap, fs::File, io::{Read, Write}, os::fd::AsRawFd, sync::{Arc, Mutex}, thread, time::{Duration, Instant}};
use zbus::{blocking::Proxy, zvariant::{OwnedFd, OwnedValue, Value}, Result};

const TEXT: [&str; 5] = ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING"];
const LARGEST: usize = 16 << 20;

#[derive(Clone)]
enum Content { Text(String), Png(Vec<u8>) }

#[derive(Clone)]
pub struct Clipboard { remote: Proxy<'static>, ours: Arc<Mutex<Option<Content>>> }

impl Clipboard {
    /// `copied` gets what is copied on this computer from now on. Ends with
    /// the remote desktop session.
    pub fn watch(remote: Proxy<'static>, copied: impl Fn(Message) + Send + 'static) -> Result<Self> {
        let signals = remote.receive_all_signals()?;
        let me = Self { remote, ours: Default::default() };
        me.remote.call::<_, _, ()>("EnableClipboard", &(HashMap::<&str, Value>::new(),))?;
        let (c, began) = (me.clone(), Instant::now());
        thread::spawn(move || for m in signals {
            match m.header().member().map(|n| n.to_string()).as_deref() {
                Some("Closed") => return,
                Some("SelectionOwnerChanged") => {
                    let Ok((o,)) = m.body().deserialize::<(HashMap<String, OwnedValue>,)>() else { continue };
                    // What was there before the phone came stays here.
                    if began.elapsed() < Duration::from_millis(700) || o.get("session-is-owner").is_some_and(|v| matches!(**v, Value::Bool(true))) { continue }
                    if let Some(m) = c.fetch(&types(&o)) { copied(m) }
                }
                Some("SelectionTransfer") => if let Ok((kind, serial)) = m.body().deserialize::<(String, u32)>() { c.give(&kind, serial) },
                _ => {}
            }
        });
        Ok(me)
    }

    pub fn set_text(&self, t: String) { self.offer(Content::Text(t), &TEXT) }
    pub fn set_png(&self, d: Vec<u8>) { self.offer(Content::Png(d), &["image/png"]) }

    fn offer(&self, c: Content, kinds: &[&str]) {
        *self.ours.lock().unwrap() = Some(c);
        if let Err(e) = self.remote.call::<_, _, ()>("SetSelection", &(HashMap::from([("mime-types", Value::from(kinds.to_vec()))]),)) { eprintln!("clipboard: {e}") }
    }

    fn give(&self, kind: &str, serial: u32) {
        let content = self.ours.lock().unwrap().clone();
        let data = match content {
            Some(Content::Text(t)) if TEXT.contains(&kind) => Some(t.into_bytes()),
            Some(Content::Png(d)) if kind == "image/png" => Some(d),
            _ => None,
        };
        let me = self.clone();
        // An app that asks and then doesn't read must not hold up the rest.
        thread::spawn(move || {
            let fd = me.remote.call::<_, _, OwnedFd>("SelectionWrite", &(serial,));
            let done = data.zip(fd.ok()).is_some_and(|(d, fd)| File::from(std::os::fd::OwnedFd::from(fd)).write_all(&d).is_ok());
            let _ = me.remote.call::<_, _, ()>("SelectionWriteDone", &(serial, done));
        });
    }

    fn fetch(&self, kinds: &[String]) -> Option<Message> {
        let has = |k: &str| kinds.iter().any(|x| x == k);
        // Copied files offer their paths as text, which is no use on a phone;
        // password managers ask not to be shared.
        if has("text/uri-list") || has("x-kde-passwordManagerHint") { return None }
        if let Some(k) = TEXT.iter().find(|k| has(k)) {
            let text = String::from_utf8(self.read(k)?).ok()?;
            return (!text.is_empty()).then_some(Message::Clipboard { text });
        }
        if has("image/png") { return self.read("image/png").filter(|d| !d.is_empty()).map(|png| Message::ClipboardImage { png }) }
        None
    }

    fn read(&self, kind: &str) -> Option<Vec<u8>> {
        let fd = self.remote.call::<_, _, OwnedFd>("SelectionRead", &(kind,)).map_err(|e| eprintln!("clipboard: {e}")).ok()?;
        let mut f = File::from(std::os::fd::OwnedFd::from(fd));
        let (mut out, mut buf, end) = (Vec::new(), vec![0; 65536], Instant::now() + Duration::from_secs(3));
        loop {
            let left = end.saturating_duration_since(Instant::now()).as_millis() as i32;
            let mut p = libc::pollfd { fd: f.as_raw_fd(), events: libc::POLLIN, revents: 0 };
            // SAFETY: one valid pollfd.
            if left == 0 || unsafe { libc::poll(&mut p, 1, left) } <= 0 { return None }
            match f.read(&mut buf) {
                Ok(0) => return Some(out),
                Ok(n) if out.len() + n <= LARGEST => out.extend(&buf[..n]),
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted) => {}
                _ => return None,
            }
        }
    }
}

/// GNOME wraps the list in a tuple.
fn types(o: &HashMap<String, OwnedValue>) -> Vec<String> {
    let list = |v: &Value| if let Value::Array(a) = v { a.iter().filter_map(|s| if let Value::Str(s) = s { Some(s.to_string()) } else { None }).collect() } else { vec![] };
    match o.get("mime-types").map(|v| &**v) {
        Some(Value::Structure(s)) => s.fields().first().map(list).unwrap_or_default(),
        Some(v) => list(v),
        None => vec![],
    }
}
