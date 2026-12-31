"""The computer's end of app-test.sh: what the real app's microphone and camera give."""
import runpy, sys, threading, time, os, subprocess
from gi.repository import GLib
import gi
gi.require_version("Gst", "1.0")
from gi.repository import Gst
Gst.init(None)
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "extras-check.py")).read().split("Gst.init(None)")[0]
exec(src)

def camera():
    if not until(lambda: "bubble-camera" in run("pw-cli", "ls", "Node").stdout, 100): return say(False, "camera never appeared")
    seen = []
    p = Gst.parse_launch("pipewiresrc target-object=bubble-camera ! videoconvert ! video/x-raw,format=GRAY8 ! appsink name=s emit-signals=true sync=false")
    def new(s):
        b = s.emit("pull-sample"); c = b.get_caps().get_structure(0)
        seen.append((time.time(), c.get_value("width"), c.get_value("height"), b.get_buffer().extract_dup(640, 1)[0])); return Gst.FlowReturn.OK
    p.get_by_name("s").connect("new-sample", new)
    p.set_state(Gst.State.PLAYING); until(lambda: len(seen) > 90, 8); p.set_state(Gst.State.NULL)
    if len(seen) < 10: return say(False, f"camera: {len(seen)} pictures")
    fps = (len(seen) - 1) / (seen[-1][0] - seen[0][0])
    say(seen[-1][1:3] == (1280, 720) and fps > 20 and len({s[3] for s in seen}) > 20, f"app camera: {seen[-1][1]}x{seen[-1][2]}, {fps:.0f} fps, {len({s[3] for s in seen})} shades")

def mic():
    if not until(lambda: "bubble-microphone" in run("pw-cli", "ls", "Node").stdout, 100): return say(False, "microphone never appeared")
    microphone()

ts = [threading.Thread(target=f) for f in (camera, mic)]
for t in ts: t.start()
for t in ts: t.join()
