// Works for bubble-host, which adds and arranges the phone's display:
//   Prepare(names)  notes where every window is, before any screen changes
//   Begin(name)     gathers the windows on that display and covers the others
//   Pointer(on)     draws the pointer into the picture, and keeps it there
//   End()           uncovers them, before the screens go back
//   Finish()        returns the windows to where they were
// If the host disappears, the last two happen by themselves.
import Clutter from 'gi://Clutter';
import Cogl from 'gi://Cogl';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const NAME = 'personal.bubble.Shell';
const XML = `<node><interface name="${NAME}">
  <method name="Prepare"><arg type="as" direction="in" name="connectors"/></method>
  <method name="Pointer"><arg type="b" direction="in" name="on"/></method>
  <method name="End"/><method name="Finish"/>
  <method name="Begin"><arg type="s" direction="in" name="connector"/><arg type="i" direction="out" name="covered"/></method>
</interface></node>`;
const MOVABLE = [Meta.WindowType.NORMAL, Meta.WindowType.DIALOG, Meta.WindowType.MODAL_DIALOG, Meta.WindowType.UTILITY];

const windows = () => global.get_window_actors().map(a => a.meta_window)
    .filter(w => w && !w.is_override_redirect() && MOVABLE.includes(w.get_window_type()));

export default class Bubble extends Extension {
    enable() {
        // install.sh sets this for GNOME Shell alone; apps it starts shouldn't inherit it.
        GLib.unsetenv('NO_AT_BRIDGE');
        this._places = null;
        this._connector = null;
        this._covers = [];
        this._returns = new Map();
        this._object = Gio.DBusExportedObject.wrapJSObject(XML, this);
        this._object.export(Gio.DBus.session, '/personal/bubble/Shell');
        this._name = Gio.bus_own_name_on_connection(Gio.DBus.session, NAME, Gio.BusNameOwnerFlags.NONE, null, null);
        Main.layoutManager.connectObject('monitors-changed', () => this._arrange(), this);
        global.display.connectObject('window-created', (_d, w) => this._created(w),
            'window-entered-monitor', (_d, _m, w) => this._strayed(w), this);
        this._allow();
        this._resume();
    }

    disable() {
        // Locking switches extensions off and on again, which shouldn't be
        // noticed by whoever is connected.
        const kept = this._places && {connector: this._connector, pointing: this._pointing, places: this._places, active: this._active, host: this._host};
        this._places = null;
        this.End();
        this.Finish();
        if (kept) {
            this._kept = kept;
            this._keptFor = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 2000, () => {
                this._keptFor = 0;
                this._kept = null;
                this._places = kept.places;
                this.Finish();
                return GLib.SOURCE_REMOVE;
            });
        }
        if (this._soon) GLib.source_remove(this._soon);
        this._soon = 0;
        delete Main.sessionMode.allowScreencast;
        Main.sessionMode.allowScreencast = this._allowed;
        global.display.disconnectObject(this);
        Main.layoutManager.disconnectObject(this);
        Gio.bus_unown_name(this._name);
        this._object.unexport();
        this._object = null;
    }

    // GNOME ends all remote access while the login or lock screen shows, which
    // are the ones somebody far away needs first. It asks this property.
    _allow() {
        const mode = Main.sessionMode;
        this._allowed = mode.allowScreencast;
        Object.defineProperty(mode, 'allowScreencast', {configurable: true, enumerable: true, get: () => true, set: v => { this._allowed = v; }});
        if (this._allowed) return;
        // It has asked already.
        this._soon = GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
            this._soon = 0;
            mode.emit('updated');
            return GLib.SOURCE_REMOVE;
        });
    }

    _resume() {
        const kept = this._kept;
        if (!kept) return;
        GLib.source_remove(this._keptFor);
        this._keptFor = 0;
        this._kept = null;
        this._places = kept.places;
        this._active = kept.active;
        this._pointing = kept.pointing;
        this._watchHost(kept.host);
        if (kept.connector) this.Begin(kept.connector);
    }

    _watchHost(host) {
        this._unwatch();
        this._host = host;
        this._watch = Gio.bus_watch_name_on_connection(Gio.DBus.session, host, Gio.BusNameWatcherFlags.NONE, null, () => this._hostLost());
    }

    PrepareAsync([connectors], call) {
        const names = new Map(connectors.map(c => [this._indexOf(c), c]));
        this._watchHost(call.get_sender());
        this._places ??= new Map(windows().map(w => [w, {
            workspace: w.is_on_all_workspaces() ? -1 : w.get_workspace()?.index() ?? -1,
            monitor: names.get(w.get_monitor()) ?? null,
            frame: w.get_frame_rect(),
            maximized: w.get_maximized(),
            fullscreen: w.is_fullscreen(),
            minimized: w.minimized,
        }]));
        this._active = global.workspace_manager.get_active_workspace_index();
        call.return_value(null);
    }

    Begin(connector) {
        this._connector = connector;
        this._arrange();
        return this._covers.length;
    }

    Pointer(on) {
        this._pointing = on;
        this._drawPointer();
    }

    End() {
        this._connector = null;
        this._pointing = false;
        this._uncover();
        if (this._later) GLib.source_remove(this._later);
        this._later = 0;
        for (const id of this._returns.values()) GLib.source_remove(id);
        this._returns.clear();
    }

    Finish() {
        this._unwatch();
        const places = this._places;
        this._places = null;
        if (!places) return;
        const alive = new Set(windows());
        for (const [w, p] of places) {
            if (!alive.has(w)) continue;
            this._toWorkspace(w, p.workspace);
            const monitor = this._indexOf(p.monitor);
            if (monitor < 0) continue;
            if (w.get_monitor() !== monitor) w.move_to_monitor(monitor);
            if (!p.maximized && !p.fullscreen) {
                if (w.get_maximized()) w.unmaximize(Meta.MaximizeFlags.BOTH);
                w.move_resize_frame(false, p.frame.x, p.frame.y, p.frame.width, p.frame.height);
            } else if (p.maximized) w.maximize(p.maximized);
        }
        this._activate();
    }

    _hostLost() {
        this._unwatch();
        this.End();
        // GNOME is about to remove the phone's display and move windows itself,
        // so the windows go back only after that.
        this._last = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 1200, () => {
            this._last = 0;
            this.Finish();
            return GLib.SOURCE_REMOVE;
        });
    }

    _unwatch() {
        if (this._watch) Gio.bus_unwatch_name(this._watch);
        this._watch = 0;
        if (this._last) GLib.source_remove(this._last);
        this._last = 0;
    }

    _indexOf(connector) { return connector ? global.backend.get_monitor_manager().get_monitor_for_connector(connector) : -1; }

    _toWorkspace(w, index) {
        // Windows on a second screen can belong to every workspace, so moving
        // them there and back forgets which one they came from.
        if (index >= 0 && index < global.workspace_manager.n_workspaces && !w.is_on_all_workspaces() && w.get_workspace()?.index() !== index)
            w.change_workspace_by_index(index, false);
    }
    _activate() {
        const ws = global.workspace_manager.get_workspace_by_index(this._active);
        if (ws && !ws.active) ws.activate(global.get_current_time());
    }

    _created(w) {
        if (!this._connector) return;
        // Its place isn't known until it is first shown.
        const actor = w.get_compositor_private();
        const id = actor?.connect('first-frame', () => { actor.disconnect(id); this._gather(w); });
    }

    // Games go full screen on a monitor of their own choice, at any time, and
    // nobody can see the covered ones.
    _strayed(w) {
        const phone = this._indexOf(this._connector);
        if (phone < 0 || this._returns.has(w) || w.get_monitor() === phone) return;
        // Not from inside the change that moved it. A game that insists gets a
        // little longer between tries, so that the two never race.
        const tries = w._bubbleTries = GLib.get_monotonic_time() - (w._bubbleLast ?? 0) < 3e6 ? (w._bubbleTries ?? 0) + 1 : 0;
        w._bubbleLast = GLib.get_monotonic_time();
        this._returns.set(w, GLib.timeout_add(GLib.PRIORITY_DEFAULT, Math.min(50 * 2 ** tries, 1600), () => {
            this._returns.delete(w);
            if (w.get_compositor_private()) this._gather(w);
            return GLib.SOURCE_REMOVE;
        }));
    }

    _gather(w) {
        const phone = this._indexOf(this._connector);
        if (phone < 0 || w.is_override_redirect() || !MOVABLE.includes(w.get_window_type())) return;
        if (w.get_monitor() !== phone) w.move_to_monitor(phone);
        const p = this._places?.get(w);
        if (p) this._toWorkspace(w, p.workspace);
        if (w.get_maximized() || w.is_fullscreen()) return;
        // A window made for a large monitor has to fit the phone.
        const area = w.get_work_area_for_monitor(phone), f = w.get_frame_rect();
        const width = Math.min(f.width, area.width), height = Math.min(f.height, area.height);
        const x = Math.max(area.x, Math.min(f.x, area.x + area.width - width));
        const y = Math.max(area.y, Math.min(f.y, area.y + area.height - height));
        if (x !== f.x || y !== f.y || width !== f.width || height !== f.height) w.move_resize_frame(false, x, y, width, height);
    }

    _arrange() {
        this._uncover();
        const phone = this._indexOf(this._connector);
        if (phone < 0) return;
        for (const w of windows()) this._gather(w);
        this._activate();
        this._drawPointer();
        Main.layoutManager.monitors.forEach((m, i) => { if (i !== phone) this._cover(m, Main.layoutManager.monitors[phone]); });
        // Windows settle a moment after the screens do.
        if (this._later) GLib.source_remove(this._later);
        this._later = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 400, () => {
            this._later = 0;
            for (const w of windows()) this._gather(w);
            return GLib.SOURCE_REMOVE;
        });
    }

    // A live copy of the phone's screen, as large as fits, on black.
    _cover(monitor, phone) {
        const k = Math.min(monitor.width / phone.width, monitor.height / phone.height);
        const cover = new Clutter.Actor({
            x: monitor.x, y: monitor.y, width: monitor.width, height: monitor.height, reactive: true,
            background_color: new Cogl.Color({red: 0, green: 0, blue: 0, alpha: 255}),
        });
        const view = new Clutter.Actor({
            x: Math.round((monitor.width - phone.width * k) / 2), y: Math.round((monitor.height - phone.height * k) / 2),
            width: Math.round(phone.width * k), height: Math.round(phone.height * k), clip_to_allocation: true,
        });
        // The cover is beside uiGroup, not in it, so it never copies itself.
        const copy = new Clutter.Clone({source: Main.layoutManager.uiGroup, x: -phone.x * k, y: -phone.y * k, scale_x: k, scale_y: k});
        const pointer = new Clutter.Actor({scale_x: k, scale_y: k});
        view.add_child(copy);
        view.add_child(pointer);
        cover.add_child(view);
        global.stage.add_child(cover);

        this._covers.push([cover, this._follow(pointer, cover, phone, k)]);
    }

    // Games ask for the pointer in the picture. GNOME's screen recording leaves
    // it out, so it is drawn here, above everything.
    _drawPointer() {
        if (this._pointer) {
            const [actor, tracker, wall] = this._pointer;
            tracker.disconnectObject(actor);
            tracker.untrack_position?.();
            actor.destroy();
            wall.destroy();
            this._pointer = null;
        }
        const m = this._pointing ? Main.layoutManager.monitors[this._indexOf(this._connector)] : null;
        if (!m) return;
        const actor = new Clutter.Actor();
        global.stage.add_child(actor);
        // The covered monitors are to the right, and nobody can see a pointer there.
        // The pointer can stand on a barrier's own line, so that is the last one inside.
        const x = m.x + m.width - 1;
        const wall = new Meta.Barrier({backend: global.backend, x1: x, x2: x, y1: m.y, y2: m.y + m.height, directions: Meta.BarrierDirection.NEGATIVE_X});
        this._pointer = [actor, this._follow(actor, actor, {x: 0, y: 0}, 1), wall];
    }

    // Keeps `pointer` looking like the real one, and where it is.
    _follow(pointer, owner, phone, k) {
        const tracker = global.backend.get_cursor_tracker?.() ?? Meta.CursorTracker.get_for_display(global.display);
        const move = () => {
            const [at] = tracker.get_pointer(), [hx, hy] = tracker.get_hot() ?? [0, 0];
            const s = pointer.pixelScale ?? 1;
            pointer.set_position((at.x - phone.x - hx * s) * k, (at.y - phone.y - hy * s) * k);
        };
        const change = () => {
            const texture = tracker.get_sprite();
            pointer.visible = !!texture;
            if (texture) {
                pointer.pixelScale = tracker.get_scale?.() ?? 1;
                pointer.content = Clutter.TextureContent.new_from_texture(texture, null);
                pointer.set_size(texture.get_width() * pointer.pixelScale, texture.get_height() * pointer.pixelScale);
            }
            move();
        };
        tracker.connectObject('cursor-changed', change, 'position-invalidated', move, owner);
        tracker.track_position?.(); // newer versions only
        change();
        return tracker;
    }

    _uncover() {
        if (!this._connector || !this._pointing) this._drawPointer();
        for (const [cover, tracker] of this._covers) {
            tracker.disconnectObject(cover);
            tracker.untrack_position?.();
            cover.destroy();
        }
        this._covers = [];
    }
}
