set -euo pipefail
version=$(awk '$1 == "MARKETING_VERSION" {print $3}' Version.xcconfig)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$(awk '/^## /{print $2;exit}' CHANGELOG.md)" == "$version" ]] ||
    { echo "Version.xcconfig must match the latest CHANGELOG.md entry" >&2; exit 1; }
export VOXLINE_DIST="$PWD/tmp/preflight"
out="$VOXLINE_DIST/release"
mkdir -p "$out"
Scripts/release-notes.sh "$version" > "$out/notes.md"
echo "Voxline $version · checking macOS and iOS"
make ios-test QUIET=1 FILTER= IOS_TEST_SCOPE=all
make test QUIET=1 FILTER=
make release VOXLINE_EMIT_LOCALIZED_STRINGS=1 VOXLINE_MAC_ARCHS="arm64 x86_64"
python3 Scripts/check-localization.py --check-unused .build/localization/mac/release \
    .build/ios/device/DerivedData/Build/Intermediates.noindex/Voxline.build/Release-iphoneos
(cd "$out" && shasum -a 256 -c SHA256SUMS.txt)
unzip -tq "$out/Voxline-$version.zip"
unzip -tq "$out/Voxline-iOS-$version.ipa"
app=.build/packaging/release/macos/Voxline.app
codesign --verify --deep --strict "$app"
archs=$(lipo -archs "$app/Contents/MacOS/Voxline")
[[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] ||
    { echo "Expected Universal Mac binary, found $archs" >&2; exit 1; }
python3 Scripts/update-homebrew-cask.py "v$version" "$out/Voxline-$version.zip" --output "$out/voxline.rb"
python3 Scripts/update-altstore-source.py "v$version" "$out/Voxline-iOS-$version.ipa" --notes "$out/notes.md" --output "$out/altstore-source.json"
echo "Voxline $version · local preflight passed · $out"
