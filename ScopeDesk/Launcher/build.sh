#!/bin/bash
# Optional Finder shortcut for the signed Mac workspace. Keep this target
# independent of both the standalone product and all driver client libraries.
set -euo pipefail
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
case "${1:-}" in
    ""|--running|--install) ;;
    *) echo 'Usage: bash ScopeDesk/Launcher/build.sh [--running|--install]' >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || exit 2
umask 077
out="$PWD/build/ScopeDesk"
mkdir -p "$out/modules"
stage=$(mktemp -d "$out/launcher.XXXXXX")
bundle="$stage/ScopeDesk.app"
mac="$bundle/Contents/MacOS"
res="$bundle/Contents/Resources"
mkdir -p "$mac" "$res"
compile=(xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -swift-version 5
         -warnings-as-errors -module-cache-path "$out/modules" -O -parse-as-library)
shared=(ScopeDesk/Acquisition/DeskHostIdentity.swift ScopeDesk/Launcher/DeskLauncher.swift)
"${compile[@]}" "${shared[@]}" ScopeDesk/Tests/DeskLauncherChecks.swift -o "$stage/check"
"$stage/check"
"${compile[@]}" ScopeDesk/Assets/{Pulse,Icon}.swift -o "$stage/icon"
"$stage/icon" "$stage/ScopeDesk.iconset"
iconutil -c icns -o "$res/ScopeDesk.icns" "$stage/ScopeDesk.iconset"
"${compile[@]}" "${shared[@]}" ScopeDesk/Launcher/Main.swift -o "$mac/ScopeDesk"
cp ScopeDesk/Launcher/Info.plist "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist"
for language in en zh-Hans; do
    sourceFile="ScopeDesk/Launcher/$language.lproj/Localizable.strings"
    plutil -lint "$sourceFile"
    mkdir -p "$res/$language.lproj"
    cp "$sourceFile" "$res/$language.lproj/"
done
codesign --sign - --timestamp=none "$bundle"
codesign --verify --strict "$bundle"
"$stage/check" --resources "$res"
echo "$bundle"
if [[ ${1:-} == --running ]]; then
    "$mac/ScopeDesk" --check
    "$stage/check" --running
elif [[ ${1:-} == --install ]]; then
    # Reserve the name before copying. Never replace a standalone product,
    # alias or a shortcut the user has already installed.
    "$mac/ScopeDesk" --check
    destination="$HOME/Applications/ScopeDesk.app"
    mkdir -p "$HOME/Applications"
    [[ ! -L "$HOME/Applications" ]] || exit 3
    mkdir "$destination"
    ditto "$bundle" "$destination"
    codesign --verify --strict "$destination"
    "$destination/Contents/MacOS/ScopeDesk" --check
    echo "$destination"
fi
