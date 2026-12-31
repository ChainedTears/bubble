#!/bin/bash
# The real app in the simulator against the real host in a throwaway session on Linux.
# Usage: app-test.sh <command that runs a UI test with BUBBLE_LINK set>
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
tar cf - app-check.py extras-check.py isolated.sh | $SSH 'tar xf - -C ~/bubble-build'
OUT="$(mktemp)"; trap 'rm -f "$OUT"' EXIT
$SSH 'rm -f ~/bubble-build/app-done; cat > ~/bubble-build/app-inner.sh; LIMIT=130 ~/bubble-build/isolated.sh app -- bash ~/bubble-build/app-inner.sh' > "$OUT" 2>&1 <<'IN' &
export WAYLAND_DISPLAY=bubble-test BUBBLE_PORT=47615 RUST_BACKTRACE=1 G_DEBUG=
B=$(getent passwd $(id -u) | cut -d: -f6)/bubble-build
H=$B/src/hosts/linux/target/release/bubble-host
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Properties.Set org.gnome.Shell OverviewActive "<false>" >/dev/null
pw-cli -m create-node adapter '{factory.name=support.null-audio-sink node.name=out media.class=Audio/Sink audio.position=[FL FR] priority.session=1000}' >/dev/null 2>&1 & S=$!
echo "LINK $($H app-link)"
$H > host.log 2>&1 & P=$!
sleep 1
python3 -c "
import struct,math,array
a=array.array('f',(0.2*math.sin(i*math.tau*660/48000) for i in range(48000*100) for _ in range(2))).tobytes()
open('t.wav','wb').write(b'RIFF'+struct.pack('<I',36+len(a))+b'WAVEfmt '+struct.pack('<IHHIIHH',16,3,2,48000,384000,8,32)+b'data'+struct.pack('<I',len(a))+a)"
pw-play t.wav & T=$!
python3 $B/app-check.py $H > check.log 2>&1 & C=$!
for i in $(seq 1000); do [ -e $B/app-done ] && break; sleep .1; done
pw-cli ls Node | grep -oE '"(bubble-|iPhone )[^"]*"' | sort | uniq -c
kill $C 2>/dev/null; grep -E "PASS|FAIL|Error" check.log
echo "host alive: $(kill -0 $P 2>&1 && echo yes)"; [ -e /proc/$P ] && for t in /proc/$P/task/*; do echo "$(cat $t/comm) $(cat $t/wchan) $(cut -d" " -f3 $t/stat)"; done | sort | uniq -c; kill $P $S $T; wait $P; echo "host exit $?"; echo "host log:"; cat host.log
IN
R=$!
for i in $(seq 240); do L="$(sed -n 's/^LINK //p' "$OUT")"; [ -n "$L" ] && break; kill -0 $R 2>/dev/null || break; sleep .25; done
sleep 1
BUBBLE_LINK="$L" "$@"
$SSH touch bubble-build/app-done
wait $R; grep -v "^LINK" "$OUT"
