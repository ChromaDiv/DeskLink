#!/bin/sh
# Builds build/DeskLink.app after running the self-test. --zip also makes a universal DeskLink-mac.zip.
# SIGN="Apple Development: …" ./build-app.sh signs with that identity, which keeps permissions and
# saved passwords working across rebuilds; without SIGN it signs ad hoc.
set -e
cd "$(dirname "$0")"
ARCH=""; [ "$1" = "--zip" ] && ARCH="--arch arm64 --arch x86_64"
swift build -c release $ARCH
BIN="$(swift build -c release $ARCH --show-bin-path)/DeskLink"
"$BIN" --selftest
APP=build/DeskLink.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/host"
cp "$BIN" "$APP/Contents/MacOS/"
strip -S "$APP/Contents/MacOS/DeskLink" # debug symbols name the folders of whoever built it
cp Info.plist "$APP/Contents/"
cp AppIcon.icns "$APP/Contents/Resources/"
cp ../host/desklink ../host/desklink-stream.c ../host/wayland.c ../host/install.sh "$APP/Contents/Resources/host/"
mkdir "$APP/Contents/Resources/host/windows"
cp ../host/windows/desklink.cs ../host/windows/install.ps1 "$APP/Contents/Resources/host/windows/"
codesign --force --sign "${SIGN:--}" "$APP"
echo "built $APP"
if [ "$1" = "--zip" ]; then rm -f build/DeskLink-mac.zip; ditto -c -k --norsrc --noextattr --keepParent "$APP" build/DeskLink-mac.zip; echo "zipped build/DeskLink-mac.zip"; fi
