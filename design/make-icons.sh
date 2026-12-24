#!/bin/sh
# Regenerates mac/AppIcon.icns from artwork.svg.
set -e
cd "$(dirname "$0")"
TMP=$(mktemp -d)
swiftc -O render.swift -o "$TMP/render"
mkdir "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
  "$TMP/render" artwork.svg "$TMP/AppIcon.iconset/icon_${s}x${s}.png" $s
  "$TMP/render" artwork.svg "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" $((s * 2))
done
cp "$TMP/AppIcon.iconset/icon_256x256.png" icon-preview.png
iconutil -c icns "$TMP/AppIcon.iconset" -o ../mac/AppIcon.icns
rm -rf "$TMP"
