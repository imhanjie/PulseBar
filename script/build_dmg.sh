#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

tag=${1:-}
version=${tag#v}
# CFBundleShortVersionString 仅保留数字部分，其他标签沿用工程版本。
if [[ "$version" =~ ^([0-9]+\.[0-9]+(\.[0-9]+)?)([-+].*)?$ ]]; then
  version=${BASH_REMATCH[1]}
else
  version=$(awk '/MARKETING_VERSION = / { sub(/;$/, "", $3); print $3; exit }' PulseBar.xcodeproj/project.pbxproj)
fi

derived="$PWD/.build/ReleaseDerivedData"
settings=(-project PulseBar.xcodeproj -scheme PulseBar -derivedDataPath "$derived"
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
  "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=${GITHUB_RUN_NUMBER:-1}")
xcodebuild -version
xcodebuild "${settings[@]}" -destination "platform=macOS,arch=$(uname -m)" test
xcodebuild "${settings[@]}" -configuration Release -destination 'generic/platform=macOS' \
  ONLY_ACTIVE_ARCH=NO 'ARCHS=arm64 x86_64' build

mkdir -p dist
stage=$(mktemp -d "$PWD/.build/PulseBar.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
chmod 755 "$stage"
app="$stage/PulseBar.app"
ditto "$derived/Build/Products/Release/PulseBar.app" "$app"
ln -s /Applications "$stage/Applications"

contents="$app/Contents"
test "$(plutil -extract CFBundleShortVersionString raw "$contents/Info.plist")" = "$version"
test -f "$contents/Resources/mediaremote-adapter.pl"
test -f "$contents/Resources/AppIcon.icns"
cmp Vendor/mediaremote-adapter/LICENSE "$contents/Resources/LICENSE"
for binary in "$contents/MacOS/PulseBar" "$contents/Frameworks/MediaRemoteAdapter.framework/MediaRemoteAdapter"; do
  lipo "$binary" -verify_arch arm64
  lipo "$binary" -verify_arch x86_64
done
codesign --verify --strict --deep --verbose=2 "$app"
codesign -dv "$app" 2>&1 | grep -Fx 'Signature=adhoc'

hdiutil create -volname PulseBar -srcfolder "$stage" -fs HFS+ -format UDZO -ov dist/PulseBar.dmg
hdiutil verify dist/PulseBar.dmg
cd dist
shasum -a 256 PulseBar.dmg > PulseBar.dmg.sha256
shasum -a 256 -c PulseBar.dmg.sha256
