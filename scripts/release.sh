#!/bin/zsh
set -euo pipefail
# 公証済みの build/DeviceDelay-<版>.dmg を作り、最後の行にそのパスを出す（publish.sh が使う）。
#
# 公証の認証は App Store Connect の API キー（キーチェーンのプロファイルは消えることがあるため）:
#   NOTARY_KEY_ID   キーの ID（~/.appstoreconnect/private_keys/AuthKey_<ID>.p8 を使う）
#   NOTARY_ISSUER   発行者の UUID
# 指定が無ければ ~/.appstore_env を読む。それも無ければ NOTARY_PROFILE（キーチェーンのプロファイル名）を使う。
#   release.sh --skip-notarize   公証せずに dmg まで（手元の確認用。名前に -unnotarized が付く）
project_dir="${0:A:h:h}"
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$project_dir/Resources/Info.plist")
skip=false; [[ "${1:-}" == --skip-notarize ]] && skip=true

# ほかの gigowat のアプリ（IThinkSo）と同じ ~/.appstore_env（ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_PATH）があれば、それを使う
if [[ -z "${NOTARY_KEY_ID:-}" && -f "$HOME/.appstore_env" ]]; then
  source "$HOME/.appstore_env"
fi
if [[ -n "${ASC_KEY_ID:-}" && -z "${NOTARY_KEY_ID:-}" ]]; then
  auth=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
elif [[ -n "${NOTARY_KEY_ID:-}" ]]; then
  auth=(--key "$HOME/.appstoreconnect/private_keys/AuthKey_$NOTARY_KEY_ID.p8" --key-id "$NOTARY_KEY_ID"
        --issuer "${NOTARY_ISSUER:?NOTARY_ISSUER も指定してください}")
else
  auth=(--keychain-profile "${NOTARY_PROFILE:-NapeProFix}")
fi
# 資格情報は、時間のかかるビルドの前に確かめる
[[ $skip == true ]] || xcrun notarytool history "${auth[@]}" >/dev/null

notarize() {   # --wait は不合格でも正常終了することがあるので、Accepted を確かめる
  local log=$(mktemp)
  xcrun notarytool submit "$1" "${auth[@]}" --wait | tee "$log" >&2
  grep -q "status: Accepted" "$log" || { echo "公証が通りませんでした: $1" >&2; exit 1; }
}

app=$("$project_dir/scripts/build-app.sh" | tail -n 1)
identity=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')
[[ -n "$identity" ]] || { echo "エラー: Developer ID Application 証明書がありません" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# dmg にだけチケットを貼っても、取り出したアプリには付いてこない。先にアプリを公証して貼る。
if [[ $skip == false ]]; then
  ditto -c -k --keepParent "$app" "$work/app.zip"
  notarize "$work/app.zip"
  xcrun stapler staple "$app" >&2
fi

mkdir -p "$work/dmg" "$project_dir/build"
ditto "$app" "$work/dmg/DeviceDelay.app"
ln -s /Applications "$work/dmg/Applications"
dmg="$project_dir/build/DeviceDelay-$version.dmg"
[[ $skip == true ]] && dmg="$project_dir/build/DeviceDelay-$version-unnotarized.dmg"
rm -f "$dmg"
hdiutil create -volname "DeviceDelay" -srcfolder "$work/dmg" -format UDZO -ov "$dmg" >/dev/null
codesign --force --timestamp --sign "$identity" "$dmg"
if [[ $skip == false ]]; then
  notarize "$dmg"
  xcrun stapler staple "$dmg" >&2
  spctl --assess --type open --context context:primary-signature -v "$dmg" >&2
fi
echo "$dmg"
