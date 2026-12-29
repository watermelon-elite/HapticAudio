#!/bin/bash
# Build a universal app and package only its signed bundle and checksum.
set -euo pipefail
cd "$(dirname "$0")/.."

derived="${DERIVED_DATA_PATH:-$PWD/Build/DerivedData}"
output="$PWD/Build/releases"
mkdir -p "$output"
xcodebuild -project HapticAudio.xcodeproj -scheme HapticAudio \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$derived" ONLY_ACTIVE_ARCH=NO build

app="$derived/Build/Products/Release/Haptic Audio.app"
binary="$app/Contents/MacOS/Haptic Audio"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
archive="Haptic-Audio-$version-macOS.zip"

codesign --verify --strict --deep --all-architectures "$app"
architectures=$(lipo -archs "$binary")
for arch in arm64 x86_64; do
    if [[ " $architectures " != *" $arch "* ]]; then
        echo "Missing architecture $arch." >&2
        exit 1
    fi
    entitlements=$(codesign -d --arch "$arch" --entitlements - "$app")
    if [[ "$entitlements" == *"get-task-allow"* ]]; then
        echo "Refusing to ship a debuggable $arch build." >&2
        exit 1
    fi
done
if LC_ALL=C grep -aqE '/Users/|/private/var/folders/|/private/tmp/' "$binary"; then
    echo "Found a local build path in the release executable." >&2
    exit 1
fi
for notice in LICENSE-NoSpeaker.txt LICENSE-Moonshine.txt; do
    cmp "HapticAudio/$notice" "$app/Contents/Resources/$notice"
done

cd "$output"
ditto -c -k --norsrc --keepParent "$app" "$archive"
unzip -tq "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
printf 'Release files in %s\n' "$output"
