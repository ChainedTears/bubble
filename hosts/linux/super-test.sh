#!/bin/bash
# Super on the phone, against GNOME with an extension that adds Super shortcuts, whose folder is $SHORTCUTS there.
# Usage: super-test.sh <command that runs a UI test with BUBBLE_LINK set>
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
tar cf - isolated.sh tests | $SSH 'tar xf - -C ~/bubble-build' 2>/dev/null
OUT="$(mktemp)"; trap 'rm -f "$OUT"' EXIT
$SSH "SHORTCUTS='$SHORTCUTS'; "'rm -f ~/bubble-build/app-done; cat > ~/bubble-build/super-inner.sh; X=~/.local/share/gnome-shell/extensions
EXTRA="$SHORTCUTS $X/bubble@personal $HOME/bubble-build/tests/probe@test" KEEP_LOG=~/bubble-build/super-shell.log LIMIT=130 ~/bubble-build/isolated.sh super --extension probe@test -- bash ~/bubble-build/super-inner.sh; grep -o "PROBE.*" ~/bubble-build/super-shell.log' > "$OUT" 2>&1 <<'IN' &
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
H=$B/src/hosts/linux/target/release/bubble-host
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
python3 -c "
import gi; gi.require_version('Gtk','4.0')
from gi.repository import Gtk
a=Gtk.Application(application_id='t.Target')
a.connect('activate',lambda a: Gtk.ApplicationWindow(application=a,title='Target',default_width=420,default_height=420).present())
a.run([])" 2>/dev/null & W=$!
sleep 1
echo "LINK $($H app-link)"
$H > host.log 2>&1 & P=$!
for i in $(seq 1100); do [ -e $B/app-done ] && break; sleep .1; done
kill $P $W; wait $P; echo "host log:"; grep -v "SessionManager" host.log
IN
R=$!
for i in $(seq 240); do L="$(sed -n 's/^LINK //p' "$OUT")"; [ -n "$L" ] && break; kill -0 $R 2>/dev/null || break; sleep .25; done
sleep 1
BUBBLE_LINK="$L" "$@"
$SSH touch bubble-build/app-done
wait $R; grep -v "^LINK" "$OUT"
