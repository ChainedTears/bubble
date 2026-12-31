import GLib from 'gi://GLib';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
export default class Probe extends Extension {
    enable() {
        let last = '', placed = false;
        this._timer = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 30, () => {
            const [x, y, mods] = global.get_pointer();
            const w = global.get_window_actors().map(a => a.meta_window).find(w => w.title === 'Target');
            if (w && !placed && global.display.get_n_monitors() > 0) { placed = true; }
            const r = w?.get_frame_rect();
            const now = `super=${mods & 64 ? 1 : 0} left=${mods & 256 ? 1 : 0} right=${mods & 1024 ? 1 : 0} overview=${Main.overview.visible ? 1 : 0} window=${r ? [r.x, r.y, r.width, r.height].join(',') : 'none'}`;
            if (now + x !== last) { last = now + x; console.log(`PROBE ${GLib.get_monotonic_time() / 1e6} ${now} pointer=${x},${y}`); }
            // Where each stand-in game is; the client's display is the main one.
            for (const a of global.get_window_actors()) {
                const g = a.meta_window, n = global.display.get_n_monitors();
                if (!/^(wayland|x11)-/.test(g?.title ?? '')) continue;
                const f = g.get_frame_rect();
                const at = `PLACE ${g.title} client=${n > 1 && g.get_monitor() === global.display.get_primary_monitor()} full=${g.is_fullscreen()} visible=${a.visible && a.opacity > 0} ${f.x},${f.y} ${f.width}x${f.height}`;
                if (this._at !== at) { this._at = at; console.log(at); }
            }
            return true;
        });
    }
    disable() { GLib.source_remove(this._timer); }
}
