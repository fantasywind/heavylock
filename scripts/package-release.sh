#!/bin/bash
# Package a signed, notarized dist/HeavyLock.app for release:
#   dist/HeavyLock-<v>.zip, dist/heavy-<v>.tar.gz (CLI only), dist/appcast.xml (Sparkle), dist/SHA256SUMS
# Usage: SPARKLE_PRIVATE_KEY=... scripts/package-release.sh <version>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
V="$1"
cd "$ROOT/dist"
# the daemon ships inside the app; refuse to package a bundle without a signed heavyd
[[ -x HeavyLock.app/Contents/MacOS/heavyd ]] || { echo "heavyd missing from HeavyLock.app" >&2; exit 1; }
codesign --verify --strict HeavyLock.app/Contents/MacOS/heavyd
rm -f "HeavyLock-$V.zip" "heavy-$V.tar.gz" appcast.xml SHA256SUMS
ditto -c -k --keepParent HeavyLock.app "HeavyLock-$V.zip"
listing="$(unzip -l "HeavyLock-$V.zip")"
[[ "$listing" == *"HeavyLock.app/Contents/MacOS/heavyd"* ]] || { echo "heavyd missing from HeavyLock-$V.zip" >&2; exit 1; }
tar -czf "heavy-$V.tar.gz" -C "$ROOT" bin/heavy LICENSE README.md

sign_update="$ROOT/app/.build/artifacts/sparkle/Sparkle/bin/sign_update"
[[ -x "$sign_update" ]] || { echo "sign_update not found (build the app first)" >&2; exit 1; }
attrs="$(printf '%s' "$SPARKLE_PRIVATE_KEY" | "$sign_update" --ed-key-file - "HeavyLock-$V.zip")"
build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' HeavyLock.app/Contents/Info.plist)"
cat >appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>HeavyLock</title>
    <item>
      <title>$V</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$V</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>https://github.com/fantasywind/heavylock/releases/tag/v$V</sparkle:releaseNotesLink>
      <enclosure url="https://github.com/fantasywind/heavylock/releases/download/v$V/HeavyLock-$V.zip" type="application/octet-stream" $attrs/>
    </item>
  </channel>
</rss>
XML
shasum -a 256 "HeavyLock-$V.zip" "heavy-$V.tar.gz" >SHA256SUMS
ls -la "HeavyLock-$V.zip" "heavy-$V.tar.gz" appcast.xml SHA256SUMS
