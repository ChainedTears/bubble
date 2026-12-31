#!/bin/bash
# Uses the Linux window as a person would, inside a throwaway GNOME session on
# Linux: shows a code, types it, connects, points, types, resizes.
# Usage: app-window-test.sh <folder for pictures>
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
IMAGE=bubble-app ./dev.sh build --release --features app 2>&1 | grep -E "^(error|warning)" -A7
tar cf - isolated.sh | $SSH 'tar xf - -C ~/bubble-build' 2>/dev/null
cat > /tmp/bubble-window-$$ <<'OUT'
cd ~/bubble-build; rm -rf pictures; mkdir pictures
cat > window-host.sh <<'IN'
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
python3 -c "
import gi,time; gi.require_version('Gtk','4.0')
from gi.repository import Gtk
def draw(a,c,w,h): c.set_source_rgb(1,.8,.2); c.arc(200+150*__import__('math').sin(time.time()*3),200,40,0,6.3); c.fill()
def go(a):
    d=Gtk.DrawingArea(); d.set_draw_func(draw); d.add_tick_callback(lambda *_: (d.queue_draw(), True)[1])
    Gtk.ApplicationWindow(application=a,title='Target',default_width=420,default_height=420,child=d).present()
a=Gtk.Application(application_id='t.Target'); a.connect('activate',go); a.run([])" 2>/dev/null & W=$!
$B/src/hosts/linux/target/release/bubble-host > host.log 2>&1 & P=$!
sleep 1; $B/src/hosts/linux/target/release/bubble-host pair | grep -oE "([0-9A-Z]{5}-){3}[0-9A-Z]{5}" > $B/pictures/code
for i in $(seq 500); do [ -e $B/pictures/done ] && break; sleep .1; done
kill $P $W; wait $P; echo "host log:"; grep -v SessionManager host.log
IN
cat > window-app.sh <<'IN'
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615 BUBBLE_TEST=$B/pictures
mkdir -p ~/.local/share/fonts; cp $B/src/hosts/linux/fonts/*.ttf ~/.local/share/fonts/
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
for i in $(seq 100); do [ -s $B/pictures/code ] && break; sleep .1; done
export BUBBLE_CODE=$(cat $B/pictures/code)
timeout 45 $B/src/hosts/linux/target/release/bubble; echo "window closed, $?"; touch $B/pictures/done
IN
E=$HOME/.local/share/gnome-shell/extensions
KEEP_LOG=~/bubble-build/window-shell.log LIMIT=70 EXTRA="$E/bubble@personal $HOME/bubble-build/tests/probe@test" ./isolated.sh whost --extension probe@test -- bash ~/bubble-build/window-host.sh & 
MONITOR=1920x1200 LIMIT=70 ./isolated.sh wapp -- bash ~/bubble-build/window-app.sh
wait; grep -o "PROBE.*" window-shell.log | grep -E "super=1|left=1" | cut -c1-150 | head -8
OUT
$SSH bash -s < /tmp/bubble-window-$$ 2>&1 | grep -vE "SpiRegistry|CalendarServer|Directory not empty|SessionManager"; rm /tmp/bubble-window-$$
[ -n "$1" ] && mkdir -p "$1" && $SSH 'tar cf - -C ~/bubble-build/pictures .' | tar xf - -C "$1"
