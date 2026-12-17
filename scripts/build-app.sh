#!/bin/zsh
set -euo pipefail
# DeviceDelay.app を作る。
#   build-app.sh           /tmp/devicedelay-stage/DeviceDelay.app に作る（release.sh が使う）
#   build-app.sh install   作ったものを /Applications に上書きで入れて起動する
# Apple Silicon と Intel の両方で動くユニバーサルにする。
# Developer ID Application 証明書があればそれで署名し、Hardened Runtime を付ける（公証に必要）。
# 無ければアドホック署名（手元で試すだけ。作り直すたびにシステムオーディオ録音の許可が外れる）。
project_dir="${0:A:h:h}"
stage="/tmp/devicedelay-stage"
app="$stage/DeviceDelay.app"
rm -rf "$stage" && mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$project_dir/Resources/Info.plist" "$app/Contents/"
cp "$project_dir/Resources/AppIcon.icns" "$app/Contents/Resources/"
# -target を明示しないと既定が実際の OS より新しくなり、open が -10825 で失敗する。
# プロセスタップは macOS 14.2 から。
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target $arch-apple-macos14.2 \
    "$project_dir"/Sources/*.swift -o "$app/Contents/MacOS/DeviceDelay-$arch"
done
lipo -create "$app/Contents/MacOS/DeviceDelay-arm64" "$app/Contents/MacOS/DeviceDelay-x86_64" \
  -output "$app/Contents/MacOS/DeviceDelay"
rm "$app/Contents/MacOS/DeviceDelay-arm64" "$app/Contents/MacOS/DeviceDelay-x86_64"

identity=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')
if [[ -n "$identity" ]]; then
  codesign --force --options runtime --timestamp \
    --entitlements "$project_dir/Resources/DeviceDelay.entitlements" --sign "$identity" "$app"
else
  echo "注意: Developer ID Application 証明書が無いので、アドホック署名にします" >&2
  codesign --force --sign - "$app"
fi

if [[ "${1:-}" == install ]]; then
  pkill -x DeviceDelay || true
  for _ in {1..50}; do pgrep -x DeviceDelay >/dev/null || break; sleep 0.1; done
  # /Applications は常に上書き。古い版の控えは作らない（動いている本体へ cp で上書きしない）
  rm -rf /Applications/DeviceDelay.app
  ditto "$app" /Applications/DeviceDelay.app
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/DeviceDelay.app
  open -a /Applications/DeviceDelay.app
  echo "installed /Applications/DeviceDelay.app"
fi
echo "$app"
