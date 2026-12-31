#!/bin/bash
# Runs a command inside a throwaway headless GNOME session, so that testing
# stays out of the real desktop: own HOME, runtime dir, D-Bus, PipeWire.
# The GPU is NOT isolated; a hang here can reach the real desktop.
# Usage: isolated.sh <name> [--extension <uuid>|all] -- command...
# Exit: the command's status, or 99 if gnome-shell died.
set -u
name=$1; shift; ext=
[ "$1" = --extension ] && { ext=$2; shift 2; }
[ "$1" = -- ] && shift
if [ -z "${BUBBLE_INNER:-}" ]; then
    root=$(mktemp -d "/var/tmp/bubble-$name.XXXXXX")
    mkdir -p "$root"/{home/.config/glib-2.0/settings,home/.local/share/gnome-shell/extensions,run}
    chmod 700 "$root/run"
    printf '[org/gnome/desktop/interface]\nenable-animations=true\n[org/gnome/shell]\nwelcome-dialog-last-shown-version="999"\n' > "$root/home/.config/glib-2.0/settings/keyfile"
    mine=$root/home/.local/share/gnome-shell/extensions
    if [ "$ext" = all ]; then # every extension and setting of the real desktop, copied
        cp -r "$HOME/.local/share/gnome-shell/extensions/." "$mine/"
        dconf dump / > "$root/home/.config/glib-2.0/settings/keyfile"
    elif [ -n "$ext" ]; then
        cp -r "$HOME/.local/share/gnome-shell/extensions/$ext" "$mine/"
        printf "enabled-extensions=['%s']\n" "$ext" >> "$root/home/.config/glib-2.0/settings/keyfile"
    fi
    for e in ${EXTRA:-}; do # folders of extensions to add
        rm -rf "$mine/$(basename "$e")"; cp -r "$e" "$mine/"
        sed -i "s/^enabled-extensions=\[/&'$(basename "$e")', /" "$root/home/.config/glib-2.0/settings/keyfile"
    done
    systemd-run --user --scope --quiet --collect --unit="bubble-iso-$name-$$" -p MemoryMax=8G -- \
        env -i PATH="$PATH" LANG=C.UTF-8 USER="$USER" HOME="$root/home" XDG_RUNTIME_DIR="$root/run" \
        GSETTINGS_BACKEND=keyfile XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=GNOME BUBBLE_INNER="$root" CORE="${CORE:-}" MODE="${MODE:-}" MONITOR="${MONITOR:-1920x1080}" \
        timeout -k 5 "${LIMIT:-100}" dbus-run-session -- "$0" "$name" -- "$@" 2> "$root/noise.log"
    code=$?
    [ -n "${KEEP_LOG:-}" ] && cp "$root/shell.log" "$KEEP_LOG"
    [ -n "${KEEP_CORE:-}" ] && find "$root" -maxdepth 3 -name "core*" -type f -size +1M -exec cp {} "$KEEP_CORE" \;
    rm -rf "$root"
    exit $code
fi
pids=()
trap 'kill "${pids[@]}" 2>/dev/null' EXIT
pipewire > "$BUBBLE_INNER/pw.log" 2>&1 & pids+=($!)
sleep 0.5
wireplumber -p policy > "$BUBBLE_INNER/wp.log" 2>&1 & pids+=($!) # policy only: opens no devices
cd "$BUBBLE_INNER"; ulimit -c "${CORE:-0}" # CORE=unlimited KEEP_CORE=file keeps a crash
# The installed binary has a capability, which stops crash files; a copy doesn't.
bin=gnome-shell; [ -n "${CORE:-}" ] && cp "$(command -v gnome-shell)" "$BUBBLE_INNER/gnome-shell" && bin=$BUBBLE_INNER/gnome-shell
"$bin" ${MODE:+--mode=$MODE} --headless --virtual-monitor ${MONITOR:-1920x1080} --wayland-display bubble-test > "$BUBBLE_INNER/shell.log" 2>&1 & shell=$!; pids+=($shell)
for _ in $(seq 60); do
    gdbus introspect --session --dest org.gnome.Mutter.ScreenCast --object-path /org/gnome/Mutter/ScreenCast >/dev/null 2>&1 && break
    sleep 0.25
done
sleep 2
"$@"; code=$?
if ! kill -0 $shell 2>/dev/null; then wait $shell; echo "GNOME-SHELL DIED, status $?"; exit 99; fi
exit $code
