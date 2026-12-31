#!/bin/sh
# Builds Bubble's host and installs it on a Linux computer as a user service; no sudo.
# It isn't (re)started until asked, as that ends a connection: ./install.sh --start
# To remove: systemctl --user disable --now bubble-host, then delete
# ~/.local/bin/bubble-host, ~/.local/bin/bubble-login-screen, ~/.local/bin/bubble, app.bubble.Bubble.* and fonts/bubble
# in ~/.local/share, ~/.config/systemd/user/bubble-host.service and
# ~/.local/share/gnome-shell/extensions/bubble@personal and
# ~/.config/systemd/user/org.gnome.Shell@wayland.service.d/bubble-at-spi.conf and
# "~/.local/share/nautilus/scripts/Send to iPhone".
set -e
cd "$(dirname "$0")"
SSH="ssh -o BatchMode=yes ${BUBBLE_LINUX:?set it to the ssh name of a Linux computer}"
IMAGE=bubble-app ./dev.sh build --release --features app
$SSH 'set -e
cd ~/bubble-build/src/hosts/linux
ldd target/release/bubble-host target/release/bubble | grep "not found" && { echo "missing libraries; not installed"; exit 1; }
install -Dm755 target/release/bubble-host ~/.local/bin/bubble-host
install -Dm755 target/release/bubble ~/.local/bin/bubble
install -Dm755 login-screen.sh ~/.local/bin/bubble-login-screen
install -Dm644 bubble-host.service ~/.config/systemd/user/bubble-host.service
D=~/.local/share
mkdir -p $D/applications $D/fonts/bubble $D/icons/hicolor/256x256/apps $D/gnome-shell/extensions/bubble@personal
sed "s|^Exec=.*|Exec=$HOME/.local/bin/bubble|" package/app.bubble.Bubble.desktop > $D/applications/app.bubble.Bubble.desktop
cp package/app.bubble.Bubble.png $D/icons/hicolor/256x256/apps/
cp fonts/*.ttf $D/fonts/bubble/
cp extension/bubble@personal/* $D/gnome-shell/extensions/bubble@personal/'
if [ "$1" = --start ]; then $SSH '~/.local/bin/bubble-host enable; systemctl --user restart bubble-host && sleep 1 && systemctl --user --no-pager status bubble-host | head -12'
else echo "Installed, not started."; fi
