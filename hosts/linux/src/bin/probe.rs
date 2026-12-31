//! WARNING: uses the real GPU, which is shared with the desktop and AI servers
//! even inside isolated.sh. Get the user's OK before every run.
//!
//! Measures capture and encoding on this machine: briefly opens a virtual
//! monitor, moves the pointer on it, resizes it, and reports timings.
//! Usage: [BUBBLE_CODEC=hevc|h264] probe [output]
use bubble_host::{capture::*, display::*};
use std::{io::Write, sync::{Arc, Mutex}, time::{Duration, Instant}};

type Row = (u32, bool, usize, i64, i64, i64, u64);

fn report(name: &str, rows: &[Row]) {
    if rows.len() < 20 {
        return println!("{name}: only {} frames", rows.len());
    }
    let pick = |mut v: Vec<i64>| {
        v.sort();
        let at = |p: usize| v[(v.len() - 1) * p / 100] as f64 / 1e6;
        format!("median {:.1} p95 {:.1} max {:.1} ms", at(50), at(95), at(100))
    };
    let span = (rows[rows.len() - 1].4 - rows[0].4) as f64 / 1e9;
    println!("{name}: captured {:.1} fps", (rows[rows.len() - 1].6 - rows[0].6) as f64 / span);
    println!("  encoded {} frames, {:.1} fps, {:.1} Mbit/s, {} keyframes", rows.len(),
        (rows.len() - 1) as f64 / span, rows.iter().map(|r| r.2).sum::<usize>() as f64 * 8e-6 / span,
        rows.iter().filter(|r| r.1).count());
    println!("  interval        {}", pick(rows.windows(2).map(|w| w[1].4 - w[0].4).collect()));
    println!("  compositor->us  {}", pick(rows.iter().map(|r| r.4 - r.3).collect()));
    println!("  encode          {}", pick(rows.iter().map(|r| r.5 - r.4).collect()));
}

fn main() {
    let codec = match std::env::var("BUBBLE_CODEC").as_deref() {
        Ok("h264") => Codec::H264,
        _ => Codec::Hevc,
    };
    let mut file = std::env::args().nth(1).map(|p| std::fs::File::create(p).unwrap());
    let rows = Arc::new(Mutex::new(Vec::<Row>::new()));
    let sink = rows.clone();
    let display = VirtualDisplay::new(Cursor::Embedded).expect("virtual display");
    let first = (1878, 2670);
    let capture = Capture::start(display.node, first, 120, codec, 40_000_000, move |e| match e {
        Event::Cursor(_) => {}
        Event::Failed(m) => eprintln!("FAILED: {m}"),
        Event::Frame(f) => {
            // One stream per file: stop writing at the resize.
            if let Some(out) = file.as_mut().filter(|_| f.size == first) {
                out.write_all(f.data).unwrap();
            }
            sink.lock().unwrap().push((f.size.0, f.keyframe, f.data.len(), f.captured_ns, f.received_ns, f.encoded_ns, f.sequence));
        }
    }).expect("capture");
    let mut tick = 0u32;
    let mut move_for = |seconds: f64| {
        let end = Instant::now() + Duration::from_secs_f64(seconds);
        while Instant::now() < end {
            tick += 1;
            let _ = display.pointer_to(200.0 + (tick * 2 % 1000) as f64, 600.0);
            std::thread::sleep(Duration::from_millis(2));
        }
    };
    move_for(4.0);
    capture.request_keyframe();
    move_for(1.0);
    let resized = Instant::now();
    let before = rows.lock().unwrap().len();
    capture.resize((2034, 1398), 120);
    let mut waited = None;
    while resized.elapsed() < Duration::from_secs(3) {
        move_for(0.004);
        if waited.is_none() && rows.lock().unwrap()[before..].iter().any(|r| r.0 == 2034) {
            waited = Some(resized.elapsed());
        }
    }
    drop(capture);
    drop(display);
    let rows = rows.lock().unwrap();
    let (a, b): (Vec<Row>, Vec<Row>) = rows.iter().partition(|r| r.0 == 1878);
    report("inner screen 1878x2670", &a[a.len().min(20)..]);
    println!("resize to first new frame: {waited:?}");
    report("outer screen 2034x1398", &b[b.len().min(20)..]);
}
