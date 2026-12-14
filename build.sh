#!/bin/bash
# Build in this project only; never installs over the personal edition.
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin ]] || { echo 'Run on macOS.'; exit 1; }
version=${1:-1.0.0}; build=${2:-1}; mode=${3:-preview}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[1-9][0-9]*$ ]] || { echo 'Use x.y.z and a positive integer build number.'; exit 1; }
[[ "$mode" == preview || "$mode" == production ]] || { echo 'Mode must be preview or production.'; exit 1; }
[[ -f ReleaseConfig.plist ]] || { echo 'Run setup.sh first.'; exit 1; }
vendor="$PWD/.sparkle/2.11.0"
[[ -d "$vendor/Sparkle.framework" ]] || { echo 'Run setup.sh first.'; exit 1; }
config() { /usr/libexec/PlistBuddy -c "Print $1" ReleaseConfig.plist; }
identity=-
if [[ "$mode" == production ]]; then
  identity=${DESKQUOTE_SIGN_IDENTITY:?Set DESKQUOTE_SIGN_IDENTITY to your Developer ID Application identity.}
  [[ "$identity" == 'Developer ID Application:'* ]] || { echo 'Use a Developer ID Application identity.'; exit 1; }
fi
out="$PWD/build/$mode-$version-$build"
[[ ! -e "$out" ]] || { echo "Build already exists: $out. Move it aside or choose a new build number."; exit 1; }
mkdir -p "$PWD/build"
work=$(mktemp -d "$PWD/build/.building.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
app="$work/DeskQuote.app"; c="$app/Contents"
mkdir -p "$c/MacOS" "$c/Resources" "$c/Frameworks"
cp icon/AppIcon.icns "$c/Resources/"
cp LICENSE "$c/Resources/DeskQuote-LICENSE.txt"
cp CREDITS.txt "$c/Resources/"
license="$vendor/LICENSE"; [[ -f "$license" ]] || license="$vendor/LICENSE.txt"
cp "$license" "$c/Resources/Sparkle-LICENSE.txt"
/usr/bin/ditto "$vendor/Sparkle.framework" "$c/Frameworks/Sparkle.framework"
python3 - "$c/Info.plist" "$version" "$build" "$mode" <<'PY'
import plistlib,sys,pathlib,base64
out,v,b,mode=sys.argv[1:]; p=plistlib.loads(pathlib.Path('Info.plist').read_bytes()); c=plistlib.loads(pathlib.Path('ReleaseConfig.plist').read_bytes())
assert c['BundleIdentifier']==f"io.github.{c['Owner']}.desk-quote-custom" and c['Owner']!='gnapse'
assert c['FeedURL']==f"https://{c['Owner']}.github.io/{c['Repository']}/appcast.xml"
assert len(base64.b64decode(c['PublicKey'],validate=True))==32
# Preview and production use different preference domains, feeds and recovery folders.
# Preview never checks the public feed automatically; use the production build to test live updates.
p.update(CFBundleIdentifier=c['BundleIdentifier']+('.preview' if mode=='preview' else ''),CFBundleShortVersionString=v,CFBundleVersion=b,SUFeedURL=c['FeedURL'],SUPublicEDKey=c['PublicKey'])
if mode=='preview':
    p['CFBundleName']='Desk Quote Preview'
    p['CFBundleDisplayName']='Desk Quote Preview'
    p['SUEnableAutomaticChecks']=False
    p['SUFeedURL']=c['FeedURL'].replace('/appcast.xml','/preview-appcast.xml')
pathlib.Path(out).write_bytes(plistlib.dumps(p,sort_keys=False))
PY
# Explicit deployment target. If older API availability or either architecture fails,
# abort rather than silently claiming compatibility or replacing the installed app.
sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in arm64 x86_64; do
  xcrun --sdk macosx swiftc -swift-version 5 -O -sdk "$sdk" -target "$arch-apple-macosx14.0" \
    -F "$vendor" -framework Sparkle -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    -o "$work/DeskQuote-$arch" Sources/main.swift
done
xcrun lipo -create "$work/DeskQuote-arm64" "$work/DeskQuote-x86_64" -output "$c/MacOS/DeskQuote"
rm "$work/DeskQuote-arm64" "$work/DeskQuote-x86_64"
# Sign nested code first. Do not use --deep to sign. Preserve upstream helper entitlements.
framework="$c/Frameworks/Sparkle.framework"; inner="$framework/Versions/B"
sign() {
  if [[ "$mode" == production ]]; then
    if [[ "$1" == */Downloader.xpc ]]; then
      /usr/bin/codesign --force --sign "$identity" --options runtime --timestamp --preserve-metadata=entitlements "$1"
    else
      /usr/bin/codesign --force --sign "$identity" --options runtime --timestamp "$1"
    fi
  else
    /usr/bin/codesign --force --sign - --preserve-metadata=entitlements "$1"
  fi
}
if [[ -d "$inner/XPCServices" ]]; then
  while IFS= read -r -d '' service; do sign "$service"; done < <(find "$inner/XPCServices" -maxdepth 1 -type d -name '*.xpc' -print0)
fi
[[ -f "$inner/Autoupdate" && -d "$inner/Updater.app" ]] || { echo 'Unexpected Sparkle framework layout.'; exit 1; }
sign "$inner/Autoupdate"
sign "$inner/Updater.app"
sign "$framework"
if [[ "$mode" == production ]]; then
  /usr/bin/codesign --force --sign "$identity" --options runtime --timestamp "$app"
else
  /usr/bin/codesign --force --sign - "$app"
fi
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
xcrun lipo "$c/MacOS/DeskQuote" -verify_arch arm64 x86_64
xcrun lipo "$inner/Sparkle" -verify_arch arm64 x86_64
/usr/bin/plutil -lint "$c/Info.plist"
mv "$work" "$out"
trap - EXIT
printf 'Built: %s\n' "$out/DeskQuote.app"
