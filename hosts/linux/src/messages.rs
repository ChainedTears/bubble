//! Control messages and small media payloads. Mirrors Messages.swift: Swift's
//! enum coding and serde's default agree as long as every variant has fields,
//! hence the empty braces.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PointerTotals {
    pub x: f64,
    pub y: f64,
    pub scroll_x: f64,
    pub scroll_y: f64,
    pub sequence: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Codec { Hevc, H264 }

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Button { Left, Right, Middle }

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StreamRequest {
    pub width: i64,
    pub height: i64,
    pub scale: f64,
    pub frame_rate: i64,
    pub bitrate: i64,
    pub codec: Codec,
}

impl StreamRequest {
    /// What the host may act on: a client's numbers are never trusted as they are.
    pub fn clamped(&self) -> Self {
        Self {
            width: self.width.clamp(320, 7680) & !1,
            height: self.height.clamp(320, 7680) & !1,
            scale: if self.scale.is_finite() { self.scale.clamp(1.0, 4.0) } else { 2.0 },
            frame_rate: self.frame_rate.clamp(15, 120),
            bitrate: self.bitrate.clamp(1_000_000, 200_000_000),
            codec: self.codec,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Message {
    Start { request: StreamRequest },
    RequestKeyframe {},
    Button { button: Button, down: bool, clicks: i64, at: PointerTotals },
    Key { usage: u16, down: bool },
    Text { text: String },
    Started { width: i64, height: i64, scale: f64, codec: Codec },
    CursorImage {
        #[serde(serialize_with = "to_base64", deserialize_with = "from_base64")]
        png: Vec<u8>,
        width: f64, height: f64, hot_x: f64, hot_y: f64,
    },
    Problem { message: String },
    Ping { id: u32 },
    Pong { id: u32 },
    Clipboard { text: String },
    Bye {},
    Abilities { names: Vec<String> },
    CameraKeyframe {},
    Sound { on: bool },
    Microphone { on: bool },
    Camera { on: bool },
    /// For games: movement is passed on as it is, and the pointer is in the picture.
    Game { on: bool },
    ClipboardImage {
        #[serde(serialize_with = "to_base64", deserialize_with = "from_base64")]
        png: Vec<u8>,
    },
    FileStart { id: u32, name: String, size: i64 },
    FilePart {
        id: u32,
        #[serde(serialize_with = "to_base64", deserialize_with = "from_base64")]
        data: Vec<u8>,
    },
    FileEnd { id: u32 },
    FileAck { id: u32, received: i64 },
    FileDone { id: u32 },
    FileStop { id: u32 },
}

#[derive(Serialize, Deserialize)]
pub struct Hello { pub name: String }

/// What a host showing a code says about itself; it proves nothing yet.
#[derive(Serialize, Deserialize)]
pub struct Introduction { pub name: String, pub system: String, #[serde(serialize_with = "to_base64", deserialize_with = "from_base64")] pub key: Vec<u8> }

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Welcome<'a> {
    pub name: &'a str,
    pub session: u32,
    #[serde(serialize_with = "to_base64")]
    pub media_key: Vec<u8>,
}

fn to_base64<S: Serializer>(d: &[u8], s: S) -> Result<S::Ok, S::Error> { s.serialize_str(&STANDARD.encode(d)) }
pub(crate) fn from_base64<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
    STANDARD.decode(String::deserialize(d)?).map_err(serde::de::Error::custom)
}

pub const POINTER: u8 = 2;
pub const CURSOR: u8 = 3;

pub const AUDIO: u8 = 5;
pub const GAMEPAD: u8 = 7;

/// Each packet repeats the one before it, so a single loss is not heard.
pub fn audio(now: &[u8], before: &[u8], sequence: u32) -> Vec<u8> {
    let mut d = vec![AUDIO];
    d.extend(sequence.to_le_bytes());
    d.extend((before.len() as u16).to_le_bytes());
    d.extend(before);
    d.extend(now);
    d
}

/// This frame, the one before it, and the sequence number.
pub fn read_audio(d: &[u8]) -> Option<(&[u8], &[u8], u32)> {
    if d.len() < 8 || d[0] != AUDIO { return None }
    let n = u16::from_le_bytes([d[5], d[6]]) as usize;
    let (before, now) = d[7..].split_at_checked(n)?;
    (!now.is_empty()).then_some((now, before, u32::from_le_bytes(d[1..5].try_into().unwrap())))
}

/// Which gamepad, its state or None if it has gone, and the sequence number.
pub fn read_gamepad(d: &[u8]) -> Option<(u8, Option<crate::gamepad::State>, u32)> {
    if d.len() != 21 || d[0] != GAMEPAD { return None }
    let word = |i: usize| u32::from_le_bytes(d[i..i + 4].try_into().unwrap());
    let stick = |i: usize| i16::from_le_bytes([d[11 + i * 2], d[12 + i * 2]]);
    let state = crate::gamepad::State { buttons: word(7), sticks: std::array::from_fn(stick), triggers: [d[19], d[20]] };
    Some((d[1], (d[2] == 1).then_some(state), word(3)))
}

pub fn read_pointer(d: &[u8]) -> Option<PointerTotals> {
    if d.len() != 37 || d[0] != POINTER { return None }
    let f = |i: usize| f64::from_le_bytes(d[5 + i * 8..13 + i * 8].try_into().unwrap());
    Some(PointerTotals {
        x: f(0), y: f(1), scroll_x: f(2), scroll_y: f(3),
        sequence: u32::from_le_bytes(d[1..5].try_into().unwrap()),
    }).filter(finite)
}

pub fn pointer(t: &PointerTotals) -> Vec<u8> {
    let mut d = vec![POINTER];
    d.extend(t.sequence.to_le_bytes());
    for v in [t.x, t.y, t.scroll_x, t.scroll_y] { d.extend(v.to_le_bytes()) }
    d
}

/// Where the host says the pointer is, and the sequence number.
pub fn read_cursor(d: &[u8]) -> Option<(crate::client::CursorAt, u32)> {
    if d.len() != 30 || d[0] != CURSOR { return None }
    let small = |i: usize| f32::from_le_bytes(d[i..i + 4].try_into().unwrap()) as f64;
    let large = |i: usize| f64::from_le_bytes(d[i..i + 8].try_into().unwrap());
    let c = crate::client::CursorAt { x: small(6), y: small(10), applied_x: large(14), applied_y: large(22), visible: d[1] != 0 };
    [c.x, c.y, c.applied_x, c.applied_y].iter().all(|v| v.is_finite()).then(|| (c, u32::from_le_bytes(d[2..6].try_into().unwrap())))
}

fn finite(t: &PointerTotals) -> bool { [t.x, t.y, t.scroll_x, t.scroll_y].iter().all(|v| v.is_finite()) }

pub fn cursor(x: f32, y: f32, applied: &PointerTotals, visible: bool, sequence: u32) -> Vec<u8> {
    let mut d = vec![CURSOR, visible as u8];
    d.extend(sequence.to_le_bytes());
    d.extend(x.to_le_bytes());
    d.extend(y.to_le_bytes());
    d.extend(applied.x.to_le_bytes());
    d.extend(applied.y.to_le_bytes());
    d
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Step { pub dx: f64, pub dy: f64, pub scroll_x: f64, pub scroll_y: f64 }

/// Turns totals into steps, ignoring anything older than was applied.
#[derive(Default)]
pub struct PointerTracker { pub applied: PointerTotals }

impl PointerTracker {
    pub fn advance(&mut self, t: PointerTotals) -> Option<Step> {
        let a = self.applied;
        if t.sequence <= a.sequence || !finite(&t) { return None }
        self.applied = t;
        Some(Step { dx: t.x - a.x, dy: t.y - a.y, scroll_x: t.scroll_x - a.scroll_x, scroll_y: t.scroll_y - a.scroll_y })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::tests::vector;

    #[test]
    fn matches_swift() {
        let at = PointerTotals { x: 1.5, y: -2.0, scroll_x: 0.0, scroll_y: 3.25, sequence: 7 };
        let all = vec![
            Message::Start { request: StreamRequest { width: 1398, height: 2034, scale: 2.0, frame_rate: 120, bitrate: 40_000_000, codec: Codec::Hevc } },
            Message::RequestKeyframe {},
            Message::Button { button: Button::Left, down: true, clicks: 2, at },
            Message::Key { usage: 0xE3, down: false },
            Message::Text { text: "héllo 🫧".into() },
            Message::Started { width: 1398, height: 2034, scale: 2.0, codec: Codec::H264 },
            Message::CursorImage { png: vec![1, 2, 250], width: 24.0, height: 24.0, hot_x: 4.0, hot_y: 3.0 },
            Message::Problem { message: "no".into() },
            Message::Ping { id: 1 }, Message::Pong { id: 2 },
            Message::Clipboard { text: "a/b".into() },
            Message::Bye {},
            Message::Abilities { names: vec!["sound".into()] }, Message::CameraKeyframe {}, Message::Sound { on: true },
            Message::Microphone { on: false }, Message::Camera { on: true }, Message::Game { on: true }, Message::ClipboardImage { png: vec![9] },
            Message::FileStart { id: 7, name: "a b.txt".into(), size: 5_000_000_000 }, Message::FilePart { id: 7, data: vec![1, 2] },
            Message::FileEnd { id: 7 }, Message::FileAck { id: 7, received: 2 }, Message::FileDone { id: 7 }, Message::FileStop { id: 7 },
        ];
        let theirs: Vec<Message> = serde_json::from_slice(&vector("messages")).unwrap();
        assert_eq!(theirs, all);
        // And what this side writes has the same shape Swift wrote.
        let swift: serde_json::Value = serde_json::from_slice(&vector("messages")).unwrap();
        let numbers_equal = |a: &serde_json::Value, b: &serde_json::Value| same(a, b);
        assert!(numbers_equal(&serde_json::to_value(&all).unwrap(), &swift));
        assert_eq!(read_pointer(&vector("pointer")), Some(at));
        assert_eq!(pointer(&at), vector("pointer"));
        let c = crate::client::CursorAt { x: 10.5, y: 20.0, applied_x: 1.5, applied_y: -2.0, visible: true };
        assert_eq!(read_cursor(&vector("cursor")), Some((c, 9)));
        assert_eq!(cursor(10.5, 20.0, &at, true, 9), vector("cursor"));
        assert_eq!(audio(&[4, 5], &[1, 2, 3], 8), vector("audio"));
        assert_eq!(read_audio(&vector("audio")), Some((&[4u8, 5][..], &[1u8, 2, 3][..], 8)));
        let pad = crate::gamepad::State { buttons: 1 | 1 << 14, sticks: [-32767, 5, 6, 32767], triggers: [128, 255] };
        assert_eq!(read_gamepad(&vector("gamepad")), Some((1, Some(pad), 3)));
        assert_eq!(read_gamepad(&vector("gamepad_gone")), Some((1, None, 4)));
    }

    /// Equal, except that 2 and 2.0 are the same number.
    fn same(a: &serde_json::Value, b: &serde_json::Value) -> bool {
        use serde_json::Value::*;
        match (a, b) {
            (Number(a), Number(b)) => a.as_f64() == b.as_f64(),
            (Array(a), Array(b)) => a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same(a, b)),
            (Object(a), Object(b)) => a.len() == b.len() && a.iter().all(|(k, v)| b.get(k).is_some_and(|w| same(v, w))),
            _ => a == b,
        }
    }

    #[test]
    fn pointer_ignores_old_and_bad_totals() {
        let mut p = PointerTracker::default();
        let t = |x, sequence| PointerTotals { x, sequence, ..Default::default() };
        assert_eq!(p.advance(t(10.0, 5)).unwrap().dx, 10.0);
        assert_eq!(p.advance(t(4.0, 3)), None);
        assert_eq!(p.advance(t(f64::NAN, 9)), None);
        assert_eq!(p.advance(t(12.0, 9)).unwrap().dx, 2.0);
    }
}
