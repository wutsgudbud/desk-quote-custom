#!/bin/bash
# One-time setup. Does not modify or replace the existing Desk Quote installation.
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin ]] || { echo 'Run on macOS.'; exit 1; }
xcode-select -p >/dev/null || { echo 'Install Apple Command Line Tools with xcode-select --install first.'; exit 1; }
command -v python3 >/dev/null || { echo 'Python 3 is required.'; exit 1; }
version=2.11.0
vendor="$PWD/.sparkle/$version"
if [[ ! -x "$vendor/bin/generate_keys" || ! -d "$vendor/Sparkle.framework" ]]; then
  [[ ! -e "$vendor" ]] || { echo 'Incomplete Sparkle directory; move it aside and retry.'; exit 1; }
  mkdir -p .sparkle
  temp=$(mktemp -d "$PWD/.sparkle/download.XXXXXXXX")
  trap 'rm -rf -- "$temp"' EXIT
  # Official asset digest from the pinned release's published GitHub asset list.
  curl --fail --silent --show-error --location --proto '=https' \
    "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$temp/sparkle.tar.xz"
  printf '%s  %s\n' '34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e' "$temp/sparkle.tar.xz" | /usr/bin/shasum -a 256 -c -
  mkdir "$temp/extracted"
  /usr/bin/tar -xf "$temp/sparkle.tar.xz" -C "$temp/extracted"
  # Locate the distribution root by its signing tools, not the first framework
  # (the archive may also contain a sample app with an embedded framework).
  base=$(python3 - "$temp/extracted" <<'PYLOCATE'
import os, pathlib, sys
root = pathlib.Path(sys.argv[1])
choices = []
for key in root.rglob('generate_keys'):
    if key.parent.name != 'bin' or not key.is_file() or not os.access(key, os.X_OK):
        continue
    parent = key.parent.parent
    signer = key.parent / 'sign_update'
    framework = parent / 'Sparkle.framework'
    if signer.is_file() and os.access(signer, os.X_OK) and (framework / 'Versions/B/Sparkle').is_file():
        choices.append(parent)
if len(choices) != 1:
    print('Expected one complete Sparkle distribution; found %d.' % len(choices), file=sys.stderr)
    print('Signing tool paths: ' + ', '.join(str(p.relative_to(root)) for p in root.rglob('generate_keys')), file=sys.stderr)
    print('Framework paths: ' + ', '.join(str(p.relative_to(root)) for p in root.rglob('Sparkle.framework')), file=sys.stderr)
    sys.exit(1)
print(choices[0])
PYLOCATE
)
  echo 'Located complete Sparkle distribution.'
  # Preserve official framework symlinks and tools; omit sample applications.
  mkdir -p "$temp/vendor"
  /usr/bin/ditto "$base/Sparkle.framework" "$temp/vendor/Sparkle.framework"
  /usr/bin/ditto "$base/bin" "$temp/vendor/bin"
  for license in LICENSE LICENSE.txt; do
    if [[ -f "$base/$license" ]]; then /bin/cp "$base/$license" "$temp/vendor/$license"; fi
  done
  if [[ ! -f "$temp/vendor/LICENSE" && ! -f "$temp/vendor/LICENSE.txt" ]]; then
    curl --fail --silent --show-error --location --proto '=https' \
      "https://raw.githubusercontent.com/sparkle-project/Sparkle/$version/LICENSE" -o "$temp/vendor/LICENSE"
  fi
  /bin/mv "$temp/vendor" "$vendor"
fi
if [[ ! -f ReleaseConfig.plist ]]; then
  echo 'Enter your GitHub username, not your email or password.'
  read -r -p 'GitHub username: ' owner
  owner=$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')
  [[ "$owner" =~ ^[a-z0-9]([a-z0-9-]{0,37}[a-z0-9])?$ ]] || { echo 'Invalid GitHub username.'; exit 1; }
  [[ "$owner" != gnapse && "$owner" != unconfigured ]] || { echo 'Use your own GitHub username.'; exit 1; }
  read -r -p 'Repository name [desk-quote-custom]: ' repo
  repo=${repo:-desk-quote-custom}
  [[ "$repo" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,79}$ ]] || { echo 'Use letters, numbers, hyphens or underscores.'; exit 1; }
  bundle="io.github.$owner.desk-quote-custom"
  # The keychain account is specific to this app; never export private material into the project.
  "$vendor/bin/generate_keys" --account "$bundle"
  key=$("$vendor/bin/generate_keys" --account "$bundle" -p)
  python3 - "$owner" "$repo" "$bundle" "$key" <<'PY'
import base64,plistlib,sys,pathlib
owner,repo,bundle,key=sys.argv[1:]
assert len(base64.b64decode(key,validate=True))==32
with open('ReleaseConfig.plist','xb') as f:
    plistlib.dump(dict(Owner=owner,Repository=repo,BundleIdentifier=bundle,PublicKey=key,FeedURL=f'https://{owner}.github.io/{repo}/appcast.xml'),f)
PY
else
  echo 'Existing release identity retained (no key or repository replacement).'
fi
bash build.sh 1.0.0 1 preview
printf '\nPreview built. Quit your original Desk Quote normally, then run:\nopen %q\n' "$PWD/build/preview-1.0.0-1/DeskQuote.app"
echo 'The preview is separate. Its quotes start fresh. No release has been published.'
