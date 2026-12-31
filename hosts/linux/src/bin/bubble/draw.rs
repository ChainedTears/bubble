//! The hand-drawn parts. Mirrors Doodles.swift and OneLine.swift.
use gtk::{cairo::{Context, LineCap, LineJoin}, gdk, prelude::*};
use std::{cell::Cell, f64::consts::PI, rc::Rc};

pub type Rgb = (f64, f64, f64);
const fn rgb(v: u32) -> Rgb { ((v >> 16 & 255) as f64 / 255.0, (v >> 8 & 255) as f64 / 255.0, (v & 255) as f64 / 255.0) }
pub fn yellow() -> Rgb { if dark() { rgb(0xF8CF57) } else { rgb(0xF6C744) } }
pub fn ink() -> Rgb { if dark() { rgb(0xF6F4EF) } else { rgb(0x191615) } }
pub fn pink() -> Rgb { if dark() { rgb(0xF0A3B5) } else { rgb(0xE58BA3) } }

thread_local! { static DARK: Cell<bool> = const { Cell::new(true) } }
pub fn dark() -> bool { DARK.get() }
pub fn set_dark(d: bool) { DARK.set(d) }

type Points = Vec<(f64, f64)>;

/// Joins points as an unsteady hand would.
fn hand(cr: &Context, points: &[(f64, f64)], seed: i32, amount: f64, width: f64, c: Rgb) {
    let phase = seed as f64 * 1.9;
    let closed = points.len() > 3 && points[0] == points[points.len() - 1];
    let at = |i: usize| {
        let a = (if closed && i == points.len() - 1 { 0 } else { i }) as f64 * 0.9 + phase;
        (points[i].0 + amount * (a.sin() * 0.6 + (a * 2.3 + 1.0).sin() * 0.4), points[i].1 + amount * ((a * 1.1).cos() * 0.6 + (a * 1.7 + 2.0).sin() * 0.4))
    };
    cr.new_path();
    for i in 0..points.len() { let p = at(i); if i == 0 { cr.move_to(p.0, p.1) } else { cr.line_to(p.0, p.1) } }
    stroke(cr, width, c);
}
fn stroke(cr: &Context, width: f64, c: Rgb) {
    cr.set_source_rgb(c.0, c.1, c.2);
    cr.set_line_width(width);
    cr.set_line_cap(LineCap::Round);
    cr.set_line_join(LineJoin::Round);
    let _ = cr.stroke();
}

fn line(x0: f64, y0: f64, x1: f64, y1: f64) -> Points {
    let n = (((x1 - x0).hypot(y1 - y0) / 7.0) as usize).max(3);
    (0..=n).map(|i| { let t = i as f64 / n as f64; (x0 + (x1 - x0) * t, y0 + (y1 - y0) * t) }).collect()
}
fn smile(x: f64, y: f64, w: f64, h: f64) -> Points {
    (0..=10).map(|i| { let t = i as f64 / 10.0; (x + w * t, y + 4.0 * h * t * (1.0 - t)) }).collect()
}
fn ring(x: f64, y: f64, r: f64) -> Points { let mut p: Points = (0..14).map(|i| { let a = i as f64 / 14.0 * 2.0 * PI; (x + r * a.cos(), y + r * a.sin()) }).collect(); p.push(p[0]); p }

/// Evenly spaced points around a rounded rectangle, clockwise from the middle of its foot.
pub fn frame(x: f64, y: f64, w: f64, h: f64, radius: f64, count: usize) -> Points {
    let k = radius.min(w / 2.0).min(h / 2.0).max(0.0);
    let (a, b, arc) = (w / 2.0 - k, (h - 2.0 * k).max(0.0), PI / 2.0 * k);
    let whole = 4.0 * a + 2.0 * b + 4.0 * arc;
    let bend = |cx: f64, cy: f64, from: f64, d: f64| { let t = from + if k > 0.0 { d / k } else { 0.0 }; (cx + k * t.cos(), cy + k * t.sin()) };
    let (right, foot, mid) = (x + w, y + h, x + w / 2.0);
    let mut out: Points = (0..count).map(|i| {
        let mut d = whole * i as f64 / count as f64;
        if d <= a { return (mid - d, foot) } d -= a;
        if d <= arc { return bend(x + k, foot - k, PI / 2.0, d) } d -= arc;
        if d <= b { return (x, foot - k - d) } d -= b;
        if d <= arc { return bend(x + k, y + k, PI, d) } d -= arc;
        if d <= 2.0 * a { return (x + k + d, y) } d -= 2.0 * a;
        if d <= arc { return bend(right - k, y + k, -PI / 2.0, d) } d -= arc;
        if d <= b { return (right, y + k + d) } d -= b;
        if d <= arc { return bend(right - k, foot - k, 0.0, d) } d -= arc;
        (right - k - d, foot)
    }).collect();
    out.push(out[0]);
    out
}

#[derive(Clone, Copy, PartialEq)]
pub enum Mood { Awake, Asleep, Looking }

/// A computer with a face, in a box 1.32 times as wide as it is high.
pub fn face(cr: &Context, x: f64, y: f64, height: f64, mac: bool, mood: Mood, seed: i32) {
    let u = height / 100.0;
    let p = |v: Points| -> Points { v.into_iter().map(|(a, b)| (x + a * u, y + b * u)).collect() };
    let draw = |v: Points, w: f64, wobble: f64| hand(cr, &p(v), seed, wobble * u, w * u, ink());
    let (cx, cy) = if mac {
        draw(frame(12.0, 38.0, 106.0, 54.0, 17.0, 44), 3.2, 1.1);
        draw(line(32.0, 98.0, 46.0, 98.0), 3.2, 1.1); draw(line(84.0, 98.0, 98.0, 98.0), 3.2, 1.1);
        (65.0, 62.0)
    } else {
        draw(frame(6.0, 14.0, 98.0, 66.0, 11.0, 46), 3.2, 1.1);
        draw(line(55.0, 81.0, 55.0, 94.0), 3.2, 0.5); draw(line(34.0, 97.0, 76.0, 97.0), 3.2, 1.1);
        (55.0, 44.0)
    };
    let glance = if mood != Mood::Looking { 0.0 } else if seed % 4 < 2 { -5.0 } else { 5.0 };
    let oval = |ex: f64, ey: f64, w: f64, h: f64, c: Rgb| {
        let _ = cr.save();
        cr.translate(x + ex * u, y + ey * u);
        cr.scale(w / 2.0 * u, h / 2.0 * u);
        cr.new_path();
        cr.arc(0.0, 0.0, 1.0, 0.0, 2.0 * PI);
        let _ = cr.restore();
        cr.set_source_rgb(c.0, c.1, c.2);
        let _ = cr.fill();
    };
    for side in [-1.0, 1.0] {
        let e = cx + side * 17.0;
        if mood == Mood::Asleep { draw(smile(e - 6.0, cy, 12.0, 5.0), 3.0, 0.4) } else { oval(e + glance, cy - 0.3, 7.2, 9.5, ink()) }
        if mood == Mood::Awake { oval(e + side * 11.0, cy + 8.7, 10.0, 5.5, pink()) }
    }
    match mood {
        Mood::Awake => draw(smile(cx - 8.0, cy + 8.0, 16.0, 8.0), 3.0, 0.4),
        Mood::Asleep => {
            draw(ring(cx, cy + 12.5, 2.5), 2.4, 0.3);
            let (zx, zy) = if mac { (108.0, 22.0) } else { (109.0, 15.0) };
            for (dx, dy, s) in [(0.0, 0.0, 9.0), (11.0, -12.0, 6.0)] { draw(vec![(zx + dx, zy + dy), (zx + dx + s, zy + dy), (zx + dx, zy + dy + s), (zx + dx + s, zy + dy + s)], 2.5, 0.4) }
        }
        Mood::Looking => draw(line(cx - 5.0, cy + 12.0, cx + 5.0, cy + 12.0), 3.0, 0.4),
    }
}

/// The marker stroke under an important word.
pub fn marker(cr: &Context, x: f64, y: f64, w: f64, seed: i32) {
    let p: Points = (0..=24).map(|i| { let t = i as f64 / 24.0; (x + w * t, y + 1.0 - 2.0 * t - 2.0 * (t * 2.0 * PI).sin()) }).collect();
    hand(cr, &p, seed, 0.7, 5.0, yellow());
}

pub const COUNT: usize = 220;
/// Handwriting running along the line, like eeee.
pub fn loops(cx: f64, cy: f64, w: f64, t: f64) -> Points {
    (0..=COUNT).map(|i| {
        let s = i as f64 / COUNT as f64;
        let swell = (PI * s).sin().max(0.0).powf(0.8) * (15.0 + 2.5 * (t * 1.7 + s * 5.0).sin());
        let a = s * 2.0 * PI * 5.0 - t * 5.2;
        (cx + (s - 0.5) * w + swell * a.sin(), cy - swell * (1.0 - a.cos()))
    }).collect()
}
/// Partway from one shape to another, the end trailing behind the beginning.
pub fn between(a: &[(f64, f64)], b: &[(f64, f64)], p: f64) -> Points {
    a.iter().zip(b).enumerate().map(|(i, (a, b))| {
        let q = (p * 1.5 - 0.5 * i as f64 / COUNT as f64).clamp(0.0, 1.0);
        let e = q * q * q * (q * (q * 6.0 - 15.0) + 10.0);
        (a.0 + (b.0 - a.0) * e, a.1 + (b.1 - a.1) * e)
    }).collect()
}
pub fn yellow_line(cr: &Context, points: &[(f64, f64)]) {
    cr.new_path();
    for (i, p) in points.iter().enumerate() { if i == 0 { cr.move_to(p.0, p.1) } else { cr.line_to(p.0, p.1) } }
    stroke(cr, 5.0, yellow());
}

/// Redrawn a few times a second with a new seed, so that lines shimmer.
pub fn boiling(width: i32, height: i32, draw: impl Fn(&Context, f64, f64, i32) + 'static) -> gtk::DrawingArea {
    let (area, seed) = (gtk::DrawingArea::builder().content_width(width).content_height(height).build(), Rc::new(Cell::new(0)));
    let s = seed.clone();
    area.set_draw_func(move |_, cr, w, h| draw(cr, w as f64, h as f64, s.get()));
    let weak = area.downgrade();
    gtk::glib::timeout_add_local(std::time::Duration::from_millis(280), move || {
        let Some(a) = weak.upgrade() else { return gtk::glib::ControlFlow::Break };
        if a.is_mapped() && gtk::Settings::default().is_none_or(|s| s.is_gtk_enable_animations()) { seed.set((seed.get() + 1) % 4); a.queue_draw() }
        gtk::glib::ControlFlow::Continue
    });
    area
}

/// The other computer's pointer picture at the size it should have here.
pub fn cursor(png: &[u8], w: f64, h: f64, hot: (f64, f64)) -> Option<gdk::Cursor> {
    if !(1.0..300.0).contains(&w) || !(1.0..300.0).contains(&h) { return None }
    let loader = gtk::gdk_pixbuf::PixbufLoader::new();
    loader.write(png).ok()?;
    loader.close().ok()?;
    let p = loader.pixbuf()?.scale_simple(w.round() as i32, h.round() as i32, gtk::gdk_pixbuf::InterpType::Bilinear)?;
    #[allow(deprecated)]
    let t = gdk::Texture::for_pixbuf(&p);
    Some(gdk::Cursor::from_texture(&t, hot.0 as i32, hot.1 as i32, None))
}
