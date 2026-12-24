#!/bin/sh
# Installs DeskLink's host side for the current user, in ~/.local/share/desklink. No service, no open port:
# the Mac app starts it over SSH. sudo is used only for apt packages that are missing.
set -e
cd "$(dirname "$0")"
command -v apt-get >/dev/null || { echo "DeskLink's installer needs Ubuntu or Debian (apt)."; exit 1; }
want="gcc pkg-config python3 xauth xvfb xclip sshfs pulseaudio-utils dbus libx11-dev libxext-dev libxdamage-dev libxfixes-dev libxtst-dev libxrandr-dev libavcodec-dev libavutil-dev libopus-dev zlib1g-dev"
# Ubuntu's own desktop runs on Wayland, which needs its own way of sharing the screen.
if command -v gnome-shell >/dev/null; then want="$want libpipewire-0.3-dev libglib2.0-dev"; fi
missing=""
for p in $want; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "ok installed" || missing="$missing $p"; done
have=""
for d in startxfce4 mate-session startlxqt cinnamon-session startplasma-x11 openbox-session; do command -v $d >/dev/null && have=1; done
[ -n "$have" ] || missing="$missing xfce4 xfce4-terminal dbus-x11"
if [ -n "$missing" ]; then
    if [ ! -t 0 ] && ! sudo -n true 2>/dev/null; then echo "needs a password for sudo" >&2; exit 3; fi # the app then opens Terminal
    echo "Installing:$missing"
    sudo apt-get update -qq || true
    sudo NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade $missing
fi
libs="x11 xext xdamage xfixes xtst xrandr libavcodec libavutil opus zlib"
way=""
if command -v gnome-shell >/dev/null; then way="-DWAYLAND"; libs="$libs libpipewire-0.3 gio-2.0"; fi
gcc -O3 -Wall -Wextra $way -o desklink-stream.new desklink-stream.c $(pkg-config --cflags --libs $libs) -lpthread
./desklink-stream.new --selftest
mv desklink-stream.new desklink-stream # running sessions keep the old file
chmod +x desklink
echo "DeskLink is ready on $(hostname)."
