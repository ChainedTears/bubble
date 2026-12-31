#!/bin/sh
# Builds build/bubble_<version>_amd64.deb, for Debian 13 and others with GNOME 48.
set -e
cd "$(dirname "$0")"
V="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
IMAGE=bubble-app ./dev.sh build --release --features app
$SSH "podman run --rm -i -v ~/bubble-build/src:/src -w /src/hosts/linux bubble-app sh -se $V" <<'IN'
V=$1; D=/tmp/deb; R=target/release
install -Dm755 -s $R/bubble-host $D/usr/bin/bubble-host
install -Dm755 -s $R/bubble $D/usr/bin/bubble
install -Dm755 login-screen.sh $D/usr/bin/bubble-login-screen
mkdir -p $D/usr/lib/systemd/user
sed 's|%h/.local/bin/|/usr/bin/|' bubble-host.service > $D/usr/lib/systemd/user/bubble-host.service
for f in extension.js metadata.json; do install -Dm644 extension/bubble@personal/$f $D/usr/share/gnome-shell/extensions/bubble@personal/$f; done
install -Dm644 package/app.bubble.Bubble.desktop $D/usr/share/applications/app.bubble.Bubble.desktop
install -Dm644 package/app.bubble.Bubble.png $D/usr/share/icons/hicolor/256x256/apps/app.bubble.Bubble.png
install -Dm644 -t $D/usr/share/fonts/truetype/bubble fonts/*.ttf
install -Dm644 -t $D/usr/share/doc/bubble fonts/*OFL.txt
# Lets the person at the computer make a gamepad, as Steam's rule does.
mkdir -p $D/usr/lib/udev/rules.d
echo 'KERNEL=="uinput", SUBSYSTEM=="misc", TAG+="uaccess", OPTIONS+="static_node=uinput"' > $D/usr/lib/udev/rules.d/70-bubble.rules
mkdir -p /tmp/s/debian $D/DEBIAN; cd /tmp/s; printf 'Source: bubble\n\nPackage: bubble\nArchitecture: amd64\n' > debian/control
N="$(dpkg-shlibdeps -O $D/usr/bin/bubble $D/usr/bin/bubble-host 2>/dev/null | sed 's/^shlibs:Depends=//; s/7:7\.1\.[0-9]*/7:7.1/g')"
[ -n "$N" ]
cat > $D/DEBIAN/control <<C
Package: bubble
Version: $V
Architecture: amd64
Maintainer: Bubble <noreply@example.invalid>
Section: net
Priority: optional
Depends: $N, iproute2
Recommends: gnome-shell (>= 48~), gnome-shell (<< 49~), pipewire, mesa-va-drivers | va-driver
Description: Use this computer from an iPhone, or another computer from here
 Screen, sound, keyboard, pointer, clipboard, files and gamepads over the local
 network or Tailscale, encrypted, without accounts. Sharing needs GNOME 48.
C
printf '#!/bin/sh\nudevadm control --reload 2>/dev/null; udevadm trigger --name-match=uinput 2>/dev/null\nexit 0\n' > $D/DEBIAN/postinst
chmod 755 $D/DEBIAN/postinst
dpkg-deb --root-owner-group -b $D /src/bubble_${V}_amd64.deb
dpkg-deb -I /src/bubble_${V}_amd64.deb; dpkg-deb -c /src/bubble_${V}_amd64.deb
IN
mkdir -p ../../build
$SSH "cat ~/bubble-build/src/bubble_${V}_amd64.deb" > "../../build/bubble_${V}_amd64.deb"
