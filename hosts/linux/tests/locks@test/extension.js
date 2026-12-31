// Locks and unlocks a throwaway session when asked by a file, and makes it obey
// the rules that GNOME only has for computers with a monitor.
import GLib from 'gi://GLib';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

export default class Locks {
    enable() {
        if (global.locksTest) return;
        global.locksTest = true;
        global.backend.is_headless = () => false;
        if (Main.sessionMode.isGreeter) { // GNOME has shut remote access by the time extensions load
            Main.sessionMode.emit('updated');
            console.log('LOCKTEST login screen');
            return;
        }
        const s = Main.screenShield;
        // Without this it would tell logind that the real session is locked.
        s._loginSession = {Active: true, SetLockedHintAsync: async () => {}, SetLockedHintRemote: () => {}};
        s._loginManager = {inhibit: async () => null};
        const file = GLib.get_home_dir() + '/lock';
        let was = false;
        GLib.timeout_add(GLib.PRIORITY_DEFAULT, 100, () => {
            const lock = GLib.file_test(file, GLib.FileTest.EXISTS);
            if (lock !== was) {
                was = lock;
                try { if (lock) s.lock(false); else s.deactivate(false); } catch (e) { console.log(`LOCKTEST ${e} ${e.stack}`); }
                console.log(`LOCKTEST ${lock ? 'locked' : 'unlocked'}: ${Main.sessionMode.currentMode}`);
            }
            return GLib.SOURCE_CONTINUE;
        });
    }
    disable() {}
}
