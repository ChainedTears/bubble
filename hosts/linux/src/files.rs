//! Files over the control channel, both ways. Mirrors Files.swift: only a
//! little is on its way at once, so clicks and keys aren't held up.
use crate::messages::Message;
use std::{collections::HashMap, fs::{self, File}, io::{Read, Write}, path::{Path, PathBuf}, sync::{Arc, Mutex}};

const PART: usize = 48 << 10;
const WINDOW: i64 = 288 << 10;

struct Outgoing { file: File, name: String, sent: i64, acked: i64, ended: bool }
struct Incoming { file: File, part: PathBuf, name: String, size: i64, moved: i64 }

pub enum Event { Received(PathBuf), Sent(String), Failed(String) }

type Send_ = Box<dyn Fn(&Message) + Send + Sync>;
type Report = Box<dyn Fn(Event) + Send + Sync>;

/// One phone's transfers. Dropping it abandons whatever is unfinished.
pub struct Transfers { folder: PathBuf, send: Send_, report: Report, state: Mutex<(HashMap<u32, Outgoing>, HashMap<u32, Incoming>)> }

impl Transfers {
    pub fn new(folder: PathBuf, send: impl Fn(&Message) + Send + Sync + 'static, report: impl Fn(Event) + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self { folder, send: Box::new(send), report: Box::new(report), state: Default::default() })
    }

    pub fn send(&self, path: &Path) -> Result<(), String> {
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let meta = fs::metadata(path).map_err(|e| format!("{name}: {e}"))?;
        if !meta.is_file() { return Err(format!("{name} is a folder; compress it first")) }
        let file = File::open(path).map_err(|e| format!("{name}: {e}"))?;
        let id = u32::from_le_bytes(crate::server::random()).max(1);
        let mut s = self.state.lock().unwrap();
        (self.send)(&Message::FileStart { id, name: name.clone(), size: meta.len() as i64 });
        s.0.insert(id, Outgoing { file, name, sent: 0, acked: 0, ended: false });
        self.pump(&mut s.0, id);
        Ok(())
    }

    fn pump(&self, all: &mut HashMap<u32, Outgoing>, id: u32) {
        let Some(o) = all.get_mut(&id) else { return };
        while !o.ended && o.sent - o.acked < WINDOW {
            let mut data = Vec::with_capacity(PART);
            match (&mut o.file).take(PART as u64).read_to_end(&mut data) {
                Ok(0) => { o.ended = true; (self.send)(&Message::FileEnd { id }) }
                Ok(n) => { o.sent += n as i64; (self.send)(&Message::FilePart { id, data }) }
                Err(_) => {
                    (self.send)(&Message::FileStop { id });
                    let o = all.remove(&id).unwrap();
                    return (self.report)(Event::Failed(o.name))
                }
            }
        }
    }

    /// Gives the message back if it isn't about a file.
    pub fn received(&self, m: Message) -> Option<Message> {
        let mut s = self.state.lock().unwrap();
        let (outgoing, incoming) = &mut *s;
        let mut event = None;
        match m {
            Message::FileStart { id, name, size } => {
                if incoming.contains_key(&id) || outgoing.contains_key(&id) || incoming.len() >= 64 { return None }
                let part = self.folder.join(format!(".bubble-{id}.part"));
                let _ = fs::create_dir_all(&self.folder);
                match File::create_new(&part) {
                    Ok(file) => { incoming.insert(id, Incoming { file, part, name: safe(&name), size: size.max(0), moved: 0 }); }
                    Err(e) => { eprintln!("receiving a file: {e}"); (self.send)(&Message::FileStop { id }) }
                }
            }
            Message::FilePart { id, data } => if let Some(i) = incoming.get_mut(&id) {
                if i.file.write_all(&data).is_ok() {
                    i.moved += data.len() as i64;
                    (self.send)(&Message::FileAck { id, received: i.moved });
                } else {
                    event = incoming.remove(&id).map(|i| Event::Failed(i.name.clone()));
                    (self.send)(&Message::FileStop { id });
                }
            },
            Message::FileEnd { id } => if let Some(i) = incoming.remove(&id) {
                let placed = (i.moved == i.size).then(|| place(&i.part, &self.folder, &i.name)).flatten();
                (self.send)(&if placed.is_some() { Message::FileDone { id } } else { Message::FileStop { id } });
                event = Some(placed.map_or_else(|| Event::Failed(i.name.clone()), Event::Received));
            },
            Message::FileAck { id, received } => {
                if let Some(o) = outgoing.get_mut(&id).filter(|o| received > o.acked && received <= o.sent) { o.acked = received }
                self.pump(outgoing, id);
            }
            Message::FileDone { id } => event = outgoing.remove(&id).map(|o| Event::Sent(o.name)),
            Message::FileStop { id } => event = outgoing.remove(&id).map(|o| Event::Failed(o.name)).or_else(|| incoming.remove(&id).map(|i| Event::Failed(i.name.clone()))),
            other => return Some(other),
        }
        drop(s);
        if let Some(e) = event { (self.report)(e) }
        None
    }
}

impl Drop for Incoming { fn drop(&mut self) { let _ = fs::remove_file(&self.part); } }

/// A name from the other side is never a path, nor hidden.
fn safe(name: &str) -> String {
    let s: String = name.chars().map(|c| if "/\\:".contains(c) || c.is_control() { '_' } else { c }).collect();
    let mut s = s.trim_start_matches('.');
    while s.len() > 200 { s = &s[s.chars().next().unwrap().len_utf8()..] } // keeps the extension
    if s.trim().is_empty() { "File".into() } else { s.trim().into() }
}

/// Never over an existing file.
fn place(part: &Path, folder: &Path, name: &str) -> Option<PathBuf> {
    let (base, ext) = match name.rsplit_once('.') { Some((b, e)) if !b.is_empty() => (b, format!(".{e}")), _ => (name, String::new()) };
    (1..1000).find_map(|n| {
        let f = folder.join(if n == 1 { name.to_string() } else { format!("{base} {n}{ext}") });
        fs::hard_link(part, &f).is_ok().then_some(f) // fails if there is one already
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{mpsc, Weak};

    #[test]
    fn both_ways() {
        let root = std::env::temp_dir().join(format!("bubble-files-{}", std::process::id()));
        let (a, b) = (root.join("a"), root.join("b"));
        fs::create_dir_all(&a).unwrap();
        fs::create_dir_all(&b).unwrap();
        let big: Vec<u8> = (0..3_000_001u32).map(|i| (i ^ i >> 8) as u8).collect();
        fs::write(root.join("big.bin"), &big).unwrap();
        fs::write(root.join("empty"), "").unwrap();
        fs::write(b.join("big.bin"), "old").unwrap();
        let (to_b, at_b) = mpsc::channel();
        let (to_a, at_a) = mpsc::channel();
        let (events, seen) = mpsc::channel();
        let make = |folder: &Path, tx: mpsc::Sender<Message>| { let e = events.clone(); Transfers::new(folder.into(), move |m| { let _ = tx.send(m.clone()); }, move |v| { let _ = e.send(match v { Event::Received(p) => format!("got {}", p.file_name().unwrap().to_string_lossy()), Event::Sent(n) => format!("sent {n}"), Event::Failed(n) => format!("failed {n}") }); }) };
        let (left, right) = (make(&a, to_b), make(&b, to_a));
        let run = |t: Weak<Transfers>, rx: mpsc::Receiver<Message>| std::thread::spawn(move || for m in rx { if let Some(t) = t.upgrade() { t.received(m); } });
        run(Arc::downgrade(&left), at_a); run(Arc::downgrade(&right), at_b);
        left.send(&root.join("big.bin")).unwrap();
        left.send(&root.join("empty")).unwrap();
        right.send(&root.join("big.bin")).unwrap();
        assert!(left.send(&a).is_err());
        let mut got: Vec<String> = (0..6).map(|_| seen.recv_timeout(std::time::Duration::from_secs(10)).unwrap()).collect();
        got.sort();
        assert_eq!(got, ["got big 2.bin", "got big.bin", "got empty", "sent big.bin", "sent big.bin", "sent empty"]);
        assert_eq!(fs::read(b.join("big 2.bin")).unwrap(), big);
        assert_eq!(fs::read(b.join("big.bin")).unwrap(), b"old");
        assert_eq!(fs::read_dir(&b).unwrap().count(), 3); // nothing left over
        fs::remove_dir_all(root).unwrap();
        assert_eq!((safe("../../.evil/x"), safe(".."), safe("a:b.txt")), ("_.._.evil_x".into(), "File".into(), "a_b.txt".into()));
    }
}
