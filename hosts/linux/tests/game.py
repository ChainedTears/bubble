"""A stand-in for a game: full screen on the monitor it chose, not where it was put."""
import os
import gi
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, GLib, Gtk

kind = os.environ["KIND"]

def start(app):
    w = Gtk.ApplicationWindow(application=app, title=kind, default_width=640, default_height=400)
    monitors = list(Gdk.Display.get_default().get_monitors())
    # The computer's own monitor is the largest, as games assume the best one is.
    mine = max(monitors, key=lambda m: m.get_geometry().width * m.get_geometry().height)
    print("GAME", kind, [(m.get_connector(), m.get_geometry().width) for m in monitors], "chose", mine.get_connector())
    full = lambda: (w.fullscreen_on_monitor(mine), False)[1]
    if kind.endswith("start"): full()
    w.present()
    if kind.endswith("later"): GLib.timeout_add(1200, full)
    if kind.endswith("insists"):
        for t in (300, 900, 1500, 2100): GLib.timeout_add(t, full)

a = Gtk.Application(application_id="t.Game" + kind.replace("-", ""))
a.connect("activate", start)
a.run([])
