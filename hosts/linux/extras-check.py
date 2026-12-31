"""The computer's end of extras-test.sh, inside an isolated session."""
import array, math, os, struct, subprocess, sys, threading, time, hashlib, glob
import gi
gi.require_version("Gst", "1.0"); gi.require_version("Gtk", "4.0")
from gi.repository import Gst, Gtk, GLib, Gdk
host = sys.argv[1]
def run(*a, **k): return subprocess.run(a, capture_output=True, text=True, timeout=20, **k)
def say(ok, what): print("PASS" if ok else "FAIL", what, flush=True)
def until(f, seconds=12):
    end = time.time() + seconds
    while time.time() < end:
        v = f()
        if v: return v
        time.sleep(0.2)

def microphone():
    until(lambda: "bubble-microphone" in run("pw-cli", "ls", "Node").stdout)
    time.sleep(1)
    p = subprocess.Popen(["pw-record", "--rate", "48000", "--channels", "1", "--format", "f32", "mic.wav"]); time.sleep(4); p.terminate(); p.wait()
    d = open("mic.wav", "rb").read(); i = d.find(b"data"); d = d[i + 8:]; d = d[:len(d) // 4 * 4]
    a = array.array("f", d)[-96000:]
    hz = sum(1 for x, y in zip(a, a[1:]) if x < 0 <= y) / (len(a) / 48000)
    quiet = sum(1 for i in range(0, len(a) - 480, 480) if max(a[i:i + 480]) < 0.1)
    say(abs(hz - 440) < 3 and quiet == 0, f"microphone, used by default: {hz:.0f} Hz, {quiet} gaps in {len(a) / 48000:.1f} s")

def camera():
    until(lambda: "bubble-camera" in run("pw-cli", "ls", "Node").stdout)
    for fmt in ("I420", "NV12"):
        seen = []
        p = Gst.parse_launch(f"pipewiresrc target-object=bubble-camera ! video/x-raw,format={fmt} ! videoconvert ! video/x-raw,format=RGB ! appsink name=s emit-signals=true sync=false")
        def new(s):
            b = s.emit("pull-sample"); c = b.get_caps().get_structure(0); d = b.get_buffer().extract_dup(0, 1280 * 3)
            seen.append((time.time(), c.get_value("width"), c.get_value("height"), tuple(d[600:603]), tuple(d[3000:3003]))); return Gst.FlowReturn.OK
        p.get_by_name("s").connect("new-sample", new)
        p.set_state(Gst.State.PLAYING); until(lambda: len(seen) > 45, 6); p.set_state(Gst.State.NULL)
        if len(seen) < 10: say(False, f"camera {fmt}: {len(seen)} pictures"); continue
        t, w, h, l, r = seen[-1]; fps = (len(seen) - 1) / (seen[-1][0] - seen[0][0])
        say((w, h) == (1280, 720) and l[0] > 200 and l[2] < 60 and r[2] > 200 and r[0] < 60 and fps > 25, f"camera {fmt}: {w}x{h}, {fps:.0f} fps, left {l}, right {r}")

def gamepad():
    def find():
        for f in glob.glob("/sys/class/input/event*/device/name"):
            if open(f).read().strip() == "Microsoft X-Box 360 pad": return "/dev/input/" + f.split("/")[4]
    dev = until(find)
    if not dev: return say(False, "gamepad: no device")
    time.sleep(0.5)
    fd = os.open(dev, os.O_RDONLY | os.O_NONBLOCK); keys = []; end = time.time() + 3
    while time.time() < end:
        try: d = os.read(fd, 24 * 64)
        except BlockingIOError: time.sleep(0.01); continue
        keys += [(k, c, v) for _, _, k, c, v in struct.iter_unpack("qqHHi", d) if k]
    import fcntl
    def axis(a):
        b = bytearray(24); fcntl.ioctl(fd, 0x80184540 + a, b); return struct.unpack("6i", b)[0]
    got = [axis(a) for a in (0, 5, 0x11)]
    os.close(fd)
    say((1, 0x130, 1) in keys and (1, 0x130, 0) in keys and got == [12345, 200, -1], f"gamepad: A pressed {keys.count((1, 0x130, 1))}x, axes {got}")

def sound():
    a = array.array("f", (0.4 * math.sin(i * math.tau * 880 / 48000) for i in range(48000 * 8) for _ in range(2)))
    data = a.tobytes()
    open("tone.wav", "wb").write(b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 3, 2, 48000, 48000 * 8, 8, 32) + b"data" + struct.pack("<I", len(data)) + data)
    run("pw-play", "tone.wav")

def files():
    f = os.path.expanduser("~/Downloads/big photo.bin")
    until(lambda: os.path.exists(f), 20)
    want = hashlib.sha256(bytes((i * 7 + (i >> 10)) & 255 for i in range(5000000))).hexdigest()
    say(os.path.exists(f) and hashlib.sha256(open(f, "rb").read()).hexdigest() == want, "file from the phone")
    open("to phone.txt", "w").write("hello phone\n")
    r = run(host, "send", "to phone.txt"); say(r.returncode == 0, f"file to the phone {r.stderr.strip()}")
    r = run(host, "send", "/tmp"); say(r.returncode == 1 and "folder" in r.stderr, "a folder is refused politely")

def clipboard():
    app = Gtk.Application(application_id="t.Clip"); got = []
    def start(app):
        w = Gtk.ApplicationWindow(application=app); w.set_default_size(300, 200); w.present(); c = w.get_clipboard(); tries = [0]
        def read():
            def done(c, r):
                try: got.append(c.read_text_finish(r))
                except GLib.Error as e: got.append(str(e))
                tries[0] += 1
                if got[-1] == "from the phone 🫧" or tries[0] > 20:
                    say(got[-1] == "from the phone 🫧", f"clipboard from the phone: {got[-1]!r}")
                    c.set("from linux ✓"); GLib.timeout_add(4000, app.quit)
                else: GLib.timeout_add(500, read)
            c.read_text_async(None, done); return False
        GLib.timeout_add(1500, read)
    app.connect("activate", start); app.run([])

Gst.init(None)
print("asleep prevented:", "true" in run("gdbus", "call", "--session", "--dest", "org.gnome.SessionManager", "--object-path", "/org/gnome/SessionManager", "--method", "org.gnome.SessionManager.IsInhibited", "8").stdout)
ts = [threading.Thread(target=f) for f in (microphone, camera, gamepad, sound, files)]
for t in ts: t.start()
clipboard()
for t in ts: t.join()
