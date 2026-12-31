#!/bin/sh
# Lets the devices paired with one user reach this computer's login screen too,
# before anybody has logged in. GNOME's login screen (GDM) only.
#   sudo bubble-login-screen           set it up, for the user running sudo
#   sudo bubble-login-screen remove    undo all of it
# Pairing stays the user's: whenever it changes there, it is copied here.
set -e
[ "$(id -u)" = 0 ] || { echo "Run this with sudo." >&2; exit 1; }
KEPT=/var/lib/bubble-login
START=/usr/share/gdm/greeter/autostart/bubble-login.desktop
DCONF=/etc/dconf/db/gdm.d/50-bubble
UNITS=/etc/systemd/system
OWN=/usr/local/lib/bubble-login
EXT=/usr/share/gnome-shell/extensions/bubble@personal

if [ "$1" = remove ]; then
    systemctl disable --now bubble-login.path 2>/dev/null || true
    rm -f "$START" "$DCONF" $UNITS/bubble-login.path $UNITS/bubble-login.service
    # The extension stays if it belongs to the package.
    [ -f $EXT/.bubble-login ] && rm -rf "$EXT"
    rm -rf "$KEPT" "$OWN"
    dconf update; systemctl daemon-reload
    echo "Removed."; exit 0
fi

U="${SUDO_USER:-}"
[ -n "$U" ] && [ "$U" != root ] || { echo "Run this with sudo, as the user whose devices should get in." >&2; exit 1; }
HOME_U="$(getent passwd "$U" | cut -d: -f6)"
G="$(getent passwd Debian-gdm gdm | head -1 | cut -d: -f4)"
[ -n "$G" ] && [ -d /usr/share/gdm/greeter ] || { echo "This needs GNOME's login screen (GDM)." >&2; exit 1; }
[ -f "$HOME_U/.config/bubble/identity" ] || { echo "Turn on sharing in Bubble first." >&2; exit 1; }

# Files owned by root, since the login screen runs them.
mkdir -p "$OWN"
if [ -x /usr/bin/bubble-host ]; then ln -sf /usr/bin/bubble-host "$OWN/bubble-host"
else rm -f "$OWN/bubble-host"; install -m755 "$HOME_U/.local/bin/bubble-host" "$OWN/bubble-host"; fi
if [ ! -d "$EXT" ] || [ -f "$EXT/.bubble-login" ]; then
    mkdir -p "$EXT"
    for f in extension.js metadata.json; do install -m644 "$HOME_U/.local/share/gnome-shell/extensions/bubble@personal/$f" "$EXT/$f"; done
    touch "$EXT/.bubble-login"
fi

cat > "$OWN/copy" <<C
#!/bin/sh
# Read as the user, so that a link there can't lead to anything of root's.
set -e
umask 077
mkdir -p $KEPT; chown root:$G $KEPT; chmod 750 $KEPT
for f in identity phones; do
    runuser -u '$U' -- cat '$HOME_U/.config/bubble/'\$f > $KEPT/\$f.new 2>/dev/null || : > $KEPT/\$f.new
    chown root:$G $KEPT/\$f.new; chmod 640 $KEPT/\$f.new; mv $KEPT/\$f.new $KEPT/\$f
done
C
chmod 755 "$OWN/copy"
cat > $UNITS/bubble-login.service <<C
[Unit]
Description=Copy Bubble's paired devices for the login screen
[Service]
Type=oneshot
ExecStart=$OWN/copy
C
cat > $UNITS/bubble-login.path <<C
[Unit]
Description=Watch Bubble's paired devices
[Path]
PathChanged=$HOME_U/.config/bubble/phones
PathChanged=$HOME_U/.config/bubble/identity
[Install]
WantedBy=multi-user.target
C
mkdir -p "$(dirname "$START")" "$(dirname "$DCONF")"
cat > "$START" <<C
[Desktop Entry]
Type=Application
Name=Bubble
Exec=env BUBBLE_FOLDER=$KEPT $OWN/bubble-host
NoDisplay=true
X-GNOME-AutoRestart=true
C
printf "[org/gnome/shell]\nenabled-extensions=['bubble@personal']\n" > "$DCONF"
dconf update
systemctl daemon-reload
systemctl enable --now bubble-login.path
systemctl start bubble-login.service
echo "Done. It starts with the next login screen."
