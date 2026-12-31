#!/bin/sh
# Builds build/Bubble.dmg from a fresh build of the app.
set -e
cd "$(dirname "$0")"
./make-app.sh
B="$(cd ../.. && pwd)/build"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cp -R "$B/Bubble.app" "$T/"
ln -s /Applications "$T/Applications"
cat > "$T/Read me first.txt" <<'TXT'
1. Drag Bubble to Applications and open it.
2. macOS will say it can't check Bubble, because Bubble isn't registered with
   Apple. Open System Settings, Privacy & Security, scroll down, and choose
   Open Anyway. This happens once.
3. In Bubble, allow Screen Recording and Accessibility, then show the code.

For the phone's microphone: install BlackHole 2ch (existential.audio/blackhole).
For its camera: install OBS (obsproject.com) and start its virtual camera once.
TXT
rm -f "$B/Bubble.dmg"
hdiutil create -quiet -volname Bubble -srcfolder "$T" -format UDZO "$B/Bubble.dmg"
echo "$B/Bubble.dmg"
