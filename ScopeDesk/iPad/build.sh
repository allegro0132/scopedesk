#!/bin/bash
# Generate Xcode projects from the shared native client, never touch the Mac installation.
set -euo pipefail
source "$(dirname "$0")/sources.sh"
mode=simulator
project=0
configuration=Debug
for opt in "$@"; do
    case "$opt" in
        --device|--capture)
            if [[ "$mode" != simulator ]]; then
                echo 'Select only one of --device or --capture.' >&2
                exit 2
            fi
            mode="${opt#--}" ;;
        --project) project=1 ;;
        --release) configuration=Release ;;
        *) echo 'Usage: bash ScopeDesk/iPad/build.sh [--device | --capture] [--release] [--project]' >&2; exit 2 ;;
    esac
done
dest="$ipadOut/$mode"
mkdir -p "$dest"
if [[ "$mode" == capture ]]; then
    python3 -B ScopeDesk/iPad/binding.py check "$dest/private"
fi
if [[ "$mode" != simulator ]]; then
    mkdir -p "$dest/iig"
    sdk=$(xcrun --sdk driverkit --show-sdk-path)
    classes=(PXIeProbe)
    iigFlags=(-D__IIG=1)
    if [[ "$mode" == capture ]]; then
        classes+=(PXIeClient)
        iigFlags+=(-DPXIE_TOPAZ_CLIENT=1)
    fi
    for cls in "${classes[@]}"; do
        xcrun --sdk driverkit iig --def "Driver/$cls.iig" --header "$dest/iig/$cls.h" \
            --impl "$dest/iig/$cls.iig.cpp" -- "${iigFlags[@]}" -x c++ -isysroot "$sdk" -std=c++17
    done
fi
python3 -B ScopeDesk/iPad/project.py "$mode" -- "${clientFlags[@]}" "${ipadModels[@]}" "${ipadViews[@]}" ScopeDesk/iPad/*.swift
icon="$dest/Assets.xcassets/AppIcon.appiconset"
"${compiler[@]}" ScopeDesk/Assets/{Pulse,Icon}.swift -o "$dest/draw-icon"
"$dest/draw-icon" "$icon" --ipad
echo "$dest/ScopeDesk.xcodeproj"
if [[ "$project" == 1 ]]; then exit 0; fi
platform=iOS
platformName=iphoneos
if [[ "$mode" == simulator ]]; then platform='iOS Simulator'; platformName=iphonesimulator; fi
# Signed installation is handled by Xcode on the paired iPad. This command
# intentionally needs neither an account nor a provisioning profile.
xcodebuild -project "$dest/ScopeDesk.xcodeproj" -scheme ScopeDesk \
    -destination "generic/platform=$platform" -configuration "$configuration" \
    -derivedDataPath "$dest/DerivedData" CODE_SIGNING_ALLOWED=NO build -quiet
python3 -B ScopeDesk/iPad/verify.py "$mode" \
    "$dest/DerivedData/Build/Products/$configuration-$platformName/ScopeDesk.app"
