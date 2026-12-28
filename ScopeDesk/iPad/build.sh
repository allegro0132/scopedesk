#!/bin/bash
# Generate Xcode projects from the shared native client, never touch the Mac installation.
set -euo pipefail
source "$(dirname "$0")/sources.sh"
mode=simulator
project=0
sign=0
configuration=Debug
for opt in "$@"; do
    case "$opt" in
        --device|--capture|--mini|--mini-simulator)
            if [[ "$mode" != simulator ]]; then
                echo 'Choose only one iPad target.' >&2
                exit 2
            fi
            mode="${opt#--}" ;;
        --project) project=1 ;;
        --sign) sign=1 ;;
        --release) configuration=Release ;;
        *) echo 'Usage: bash ScopeDesk/iPad/build.sh [--mini | --mini-simulator | --device | --capture] [--release] [--project | --sign]' >&2; exit 2 ;;
    esac
done
if [[ "$sign" == 1 && ( "$mode" != mini || "$project" == 1 ) ]]; then
    echo 'Use --sign with --mini for a signed device build.' >&2
    exit 2
fi
dest="$ipadOut/$mode"
mkdir -p "$dest"
if [[ "$mode" == capture ]]; then
    python3 -B ScopeDesk/iPad/binding.py check "$dest/private"
fi
if [[ "$mode" == device || "$mode" == capture ]]; then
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
views=(ScopeDesk/iPad/{Main,PadWorkspace,PadScope,PadInspector,PadFeedScreen}.swift)
if [[ "$mode" == mini* ]]; then
    inputs=("${miniModels[@]}" ScopeDesk/iPad/PadLibrary.swift)
else
    inputs=("${clientFlags[@]}" "${ipadModels[@]}" ScopeDesk/iPad/{PadAcquisition,PadBinding,PadConnectionReport,PadConnectionSheet,PadDriverAccess,PadHardware}.swift)
fi
python3 -B ScopeDesk/iPad/project.py "$mode" -- "${inputs[@]}" "${ipadViews[@]}" "${views[@]}"
icon="$dest/Assets.xcassets/AppIcon.appiconset"
"${compiler[@]}" ScopeDesk/Assets/{Pulse,Icon}.swift -o "$dest/draw-icon"
"$dest/draw-icon" "$icon" --ipad
echo "$dest/ScopeDesk.xcodeproj"
if [[ "$project" == 1 ]]; then exit 0; fi
platform=iOS
platformName=iphoneos
if [[ "$mode" == *simulator ]]; then platform='iOS Simulator'; platformName=iphonesimulator; fi
signing=(CODE_SIGNING_ALLOWED=NO)
verify=()
if [[ "$sign" == 1 ]]; then
    signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Development"
             PROVISIONING_PROFILE_SPECIFIER="${IPAD_PROFILE_NAME:-ScopeDesk iPad mini Development}")
    verify=(--signed)
fi
xcodebuild -project "$dest/ScopeDesk.xcodeproj" -scheme ScopeDesk \
    -destination "generic/platform=$platform" -configuration "$configuration" \
    -derivedDataPath "$dest/DerivedData" "${signing[@]}" build -quiet
python3 -B ScopeDesk/iPad/verify.py "$mode" \
    "$dest/DerivedData/Build/Products/$configuration-$platformName/ScopeDesk.app" ${verify[@]+"${verify[@]}"}
