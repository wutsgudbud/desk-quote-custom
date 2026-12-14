#!/bin/bash
# Export a clean source-only snapshot to a NEW folder for GitHub.
set -euo pipefail
cd "$(dirname "$0")"
[[ $# == 1 ]] || { echo 'Usage: bash export-public-source.sh /path/to/new-folder'; exit 1; }
[[ -f ReleaseConfig.plist ]] || { echo 'Run setup first.'; exit 1; }
[[ ! -e "$1" ]] || { echo 'Destination must not exist.'; exit 1; }
mkdir -p "$1"
out=$(cd "$1" && pwd -P)
mkdir -p "$out/Sources" "$out/icon" "$out/docs"
# Whitelist: no personal backup, keys, built files, metadata or user recovery data.
for f in .gitignore CREDITS.txt Info.plist LICENSE README.md SETUP.txt RELEASE-NOTES.txt ReleaseConfig.plist setup.sh build.sh release.sh export-public-source.sh Sources/main.swift icon/AppIcon.icns icon/make-icon.swift docs/index.html docs/.nojekyll; do
  [[ -f "$f" && ! -L "$f" ]] || { echo "Missing or unexpected symlink: $f"; exit 1; }
  cp -p "$f" "$out/$f"
done
# Reject unknown data in the public configuration rather than accidentally publishing it.
python3 - "$out/ReleaseConfig.plist" <<'PY'
import plistlib,sys,base64
p=plistlib.load(open(sys.argv[1],'rb')); assert set(p)=={'Owner','Repository','BundleIdentifier','PublicKey','FeedURL'}
assert len(base64.b64decode(p['PublicKey'],validate=True))==32
PY
printf 'Public source snapshot: %s\nReview its contents before uploading. No private data files copied.\n' "$out"
