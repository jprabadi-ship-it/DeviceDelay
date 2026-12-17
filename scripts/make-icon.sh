#!/bin/zsh
# アイコンを描いて Resources/AppIcon.icns にする
set -euo pipefail
d="${0:A:h:h}"; w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
swift "$d/scripts/make-icon.swift" "$w/icon.png"
set=$w/AppIcon.iconset; mkdir "$set"
for s in 16 32 128 256 512; do
  sips -z $s $s "$w/icon.png" --out "$set/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$w/icon.png" --out "$set/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$set" -o "$d/Resources/AppIcon.icns"
mkdir -p "$d/design" && cp "$w/icon.png" "$d/design/icon.png"
echo "$d/Resources/AppIcon.icns"
