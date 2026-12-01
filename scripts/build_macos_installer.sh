#!/bin/bash
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: build_macos_installer.sh VERSION OUTPUT_DIR

Build TriSystems-Apple-Watch.dmg for macOS 15 or newer (Apple silicon
and Intel). VERSION must have three numeric components, such as 1.3.0.
Requires macOS and Xcode Command Line Tools on the build machine.
The app and relay are signed ad hoc. The image is not notarized.
HELP
}

if [[ $# -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
    usage
    exit 0
fi
if [[ $# -ne 2 ]]; then
    usage >&2
    exit 2
fi
if [[ ! "$1" =~ ^(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$ ]]; then
    printf 'Invalid version: %s. Use three numeric components, such as 1.3.0.\n' "$1" >&2
    exit 2
fi

version=$1
project_dir="$(cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
/bin/mkdir -p -- "$2"
output_dir="$(cd -- "$2" && pwd -P)"
output_image="$output_dir/TriSystems-Apple-Watch.dmg"
if [[ -e "$output_image" && ! -f "$output_image" || -L "$output_image" ]]; then
    printf 'Refusing to replace an output path that is not a regular file: %s\n' "$output_image" >&2
    exit 1
fi

staging="$(/usr/bin/mktemp -d "$output_dir/.trisystems-installer.XXXXXXXX")"
trap '/bin/rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
umask 022
export COPYFILE_DISABLE=1

volume="$staging/volume"
app="$volume/TriSystems Installer.app"
contents="$app/Contents"
installer="$contents/MacOS/TriSystemsInstaller"
relay="$contents/Helpers/TriSystemsWorkoutRelay"
sources="$staging/sources"
/bin/mkdir -p "$contents/MacOS" "$contents/Helpers" \
    "$contents/Resources/scripts" "$contents/Resources/docs" "$sources"

cd -- "$project_dir"
/usr/bin/install -m 644 macos/TriSystemsInstaller.swift macos/TriSystemsWorkoutRelay.swift "$sources/"
/usr/bin/install -m 644 macos/InstallerInfo.plist "$contents/Info.plist"
/usr/bin/install -m 755 scripts/install_trisystems_icloud.sh "$contents/Resources/scripts/"
/usr/bin/install -m 644 scripts/trisystems_apple_watch.user.js "$contents/Resources/scripts/"
/usr/bin/install -m 644 docs/trisystems_apple_watch.html "$contents/Resources/docs/"

cd -- "$sources"
sdk="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"

build_universal() {
    local name=$1 destination=$2 arch
    for arch in arm64 x86_64; do
        /usr/bin/xcrun --sdk macosx swiftc -O -sdk "$sdk" \
            -target "$arch-apple-macosx15.0" -module-name "$name" \
            -module-cache-path "$staging/modules/$arch" \
            "$name.swift" -o "$staging/$name-$arch"
    done
    /usr/bin/xcrun lipo -create "$staging/$name-arm64" "$staging/$name-x86_64" \
        -output "$destination"
    /usr/bin/xcrun lipo "$destination" -verify_arch arm64 x86_64
}

build_universal TriSystemsInstaller "$installer"
build_universal TriSystemsWorkoutRelay "$relay"

plist="$contents/Info.plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$plist"
/usr/bin/plutil -insert CFBundleVersion -string "$version" "$plist"
/usr/bin/plutil -lint -s "$plist"

/usr/bin/codesign --force --sign - --timestamp=none \
    --identifier io.github.rrr3try.trisystems.workout-relay "$relay"
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --strict --all-architectures "$relay"
/usr/bin/codesign --verify --strict --deep --all-architectures "$app"

candidate="$staging/TriSystems-Apple-Watch.dmg"
/usr/bin/hdiutil create -srcfolder "$volume" -fs HFS+ -format UDZO \
    -volname 'TriSystems Apple Watch' -nospotlight "$candidate" >&2
if ! /usr/bin/hdiutil verify -quiet "$candidate"; then
    printf 'Disk image verification failed.\n' >&2
    exit 1
fi
/bin/chmod 644 "$candidate"
/bin/mv -fh -- "$candidate" "$output_image"
printf '%s\n' "$output_image"
