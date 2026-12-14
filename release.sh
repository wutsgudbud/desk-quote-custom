#!/bin/bash
# Prepare a signed release archive and appcast locally. No uploads or Git changes.
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin ]] || { echo 'Run on macOS.'; exit 1; }
[[ $# -ge 3 && $# -le 4 ]] || { echo 'Usage: bash release.sh VERSION BUILD NOTES.txt [production|preview]'; exit 1; }
version=$1; build=$2; notes=$3; mode=${4:-production}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[1-9][0-9]*$ && -f "$notes" ]] || { echo 'Invalid version, build or notes file.'; exit 1; }
[[ "$mode" == production || "$mode" == preview ]] || exit 1
[[ -s "$notes" ]] || { echo 'Write release notes first.'; exit 1; }
[[ -f ReleaseConfig.plist ]] || { echo 'Run setup.sh first.'; exit 1; }
config() { /usr/libexec/PlistBuddy -c "Print $1" ReleaseConfig.plist; }
owner=$(config Owner); repo=$(config Repository); bundle=$(config BundleIdentifier); public=$(config PublicKey)
vendor="$PWD/.sparkle/2.11.0"; signer="$vendor/bin/sign_update"
[[ $("$vendor/bin/generate_keys" --account "$bundle" -p) == "$public" ]] || { echo 'Signing key mismatch. Recover the original key before releasing.'; exit 1; }
if [[ "$mode" == production ]]; then
  echo 'PRODUCTION: free ad-hoc signing and EdDSA updates; not Apple-notarized. Gatekeeper may restrict initial installation.'
else
  echo 'PREVIEW: for your own testing only. Not notarized; do not distribute to other users.'
fi
out="$PWD/dist/$mode-$version-$build"
[[ ! -e "$out" ]] || { echo "Output already exists: $out"; exit 1; }
# Every release is built fresh, rather than packaging an existing personal installation.
bash build.sh "$version" "$build" "$mode"
app="$PWD/build/$mode-$version-$build/DeskQuote.app"
mkdir -p "$PWD/dist"
work=$(mktemp -d "$PWD/dist/.release.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

/usr/bin/codesign --verify --deep --strict "$app"
asset="DeskQuote-$version-$build.zip"; tag="v$version"; feed=appcast.xml; actual_bundle="$bundle"
if [[ "$mode" == preview ]]; then
  asset="DeskQuote-Preview-$version-$build.zip"; tag="preview-v$version-$build"; feed=preview-appcast.xml; actual_bundle="$bundle.preview"
fi
# Both channels use the verified metadata-minimized archive format.
# Preserve executable modes and symlinks. No security attributes are changed on the local app.
  (cd "$(dirname "$app")"; unset ZIPOPT; /usr/bin/zip -q -X -y -r "$work/$asset" DeskQuote.app)
  python3 - "$work/$asset" <<'PRIVACY_CHECK'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    for i in z.infolist():
        parts = i.filename.split('/')
        if (parts[0] != 'DeskQuote.app' or any(p in ('__MACOSX', '.DS_Store') or p.startswith('._') for p in parts) or i.extra or i.comment):
            raise SystemExit('Unexpected archive metadata: ' + i.filename)
    if z.comment or z.testzip() is not None:
        raise SystemExit('Unexpected ZIP comment or invalid archive')
print('ZIP metadata check passed.')
PRIVACY_CHECK
  /usr/bin/ditto -x -k "$work/$asset" "$work/verify-app"
  /usr/bin/codesign --verify --deep --strict "$work/verify-app/DeskQuote.app"
  rm -rf -- "$work/verify-app"
/usr/bin/unzip -tq "$work/$asset"
sig=$("$signer" --account "$bundle" -p "$work/$asset")
"$signer" --account "$bundle" --verify "$work/$asset" "$sig"
python3 - "$work" "$asset" "$feed" "$tag" "$owner" "$repo" "$actual_bundle" "$version" "$build" "$notes" "$sig" <<'PY'
import sys,pathlib,xml.etree.ElementTree as E,html,base64,email.utils,datetime
work,asset,feed,tag,owner,repo,bundle,version,build,notes,sig=sys.argv[1:]
p=pathlib.Path(work); assert len(base64.b64decode(sig,validate=True))==64
ns='http://www.andymatuschak.org/xml-namespaces/sparkle'; E.register_namespace('sparkle',ns)
def q(s):return '{'+ns+'}'+s
rss=E.Element('rss',{'version':'2.0'}); ch=E.SubElement(rss,'channel'); E.SubElement(ch,'title').text='Desk Quote Updates'; E.SubElement(ch,'link').text=f'https://{owner}.github.io/{repo}/'; E.SubElement(ch,'description').text='Desk Quote software updates'; E.SubElement(ch,q('bundleIdentifier')).text=bundle
item=E.SubElement(ch,'item'); E.SubElement(item,'title').text=f'Desk Quote {version}'; E.SubElement(item,q('version')).text=build; E.SubElement(item,q('shortVersionString')).text=version; E.SubElement(item,q('minimumSystemVersion')).text='14.0'; E.SubElement(item,'pubDate').text=email.utils.format_datetime(datetime.datetime.now(datetime.timezone.utc));
text=pathlib.Path(notes).read_text(); assert len(text.encode())<=50000, 'Release notes too large'; E.SubElement(item,'description').text='<p>'+html.escape(text).replace('\n','<br/>')+'</p>'
E.SubElement(item,'enclosure',{'url':f'https://github.com/{owner}/{repo}/releases/download/{tag}/{asset}',q('edSignature'):sig,'length':str((p/asset).stat().st_size),'type':'application/octet-stream'})
E.indent(rss,space='  '); E.ElementTree(rss).write(p/feed,encoding='utf-8',xml_declaration=True)
(p/'RELEASE-NOTES.txt').write_text(text); (p/'UPLOAD.txt').write_text(f'Tag: {tag}\nAsset: {asset}\nFeed: {feed}\nRepository: https://github.com/{owner}/{repo}\nUpload the asset to a GitHub release with this exact tag first, then publish the signed XML unchanged in docs/{feed}.\n')
PY
"$signer" --account "$bundle" "$work/$feed"
"$signer" --account "$bundle" --verify "$work/$feed"
# Integrity manifest for the local release files. Signed feed must never be edited after signing.
(cd "$work"; /usr/bin/shasum -a 256 "$asset" "$feed" > SHA256SUMS.txt; /usr/bin/shasum -a 256 -c SHA256SUMS.txt)
mv "$work" "$out"
trap - EXIT
printf '\nPrepared: %s\nNothing uploaded. Read UPLOAD.txt.\n' "$out"
