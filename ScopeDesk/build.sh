#!/bin/bash
# Standalone build, no entitlements, extension installation or external dependencies.
source "$(dirname "$0")/swift.sh"
case "${1:-}" in
    ""|--mcp-only) ;;
    *) echo "Usage: bash ScopeDesk/build.sh [--mcp-only]" >&2; exit 2 ;;
esac
"${compiler[@]}" -O -whole-module-optimization "${server[@]}" -o "$out/scopedesk-mcp"
echo "$out/scopedesk-mcp"
if [[ "${1:-}" != --mcp-only ]]; then
    bundle="$out/ScopeDesk.app"
    mac="$bundle/Contents/MacOS"
    resources="$bundle/Contents/Resources"
    mkdir -p "$mac" "$resources/Manual/Docs"
    cp ScopeDesk/README.md "$resources/Manual/"
    cp ScopeDesk/Docs/*.md "$resources/Manual/Docs/"
    "${compiler[@]}" ScopeDesk/Assets/{Pulse,Icon}.swift -o "$out/draw-icon"
    "$out/draw-icon" "$out/ScopeDesk.iconset"
    /usr/bin/iconutil -c icns -o "$resources/ScopeDesk.icns" "$out/ScopeDesk.iconset"
    "${compiler[@]}" -O -whole-module-optimization "${appSources[@]}" ScopeDesk/App/Main.swift -o "$mac/ScopeDesk"
    cp ScopeDesk/Info.plist "$bundle/Contents/Info.plist"
    cp "$out/scopedesk-mcp" "$mac/scopedesk-mcp"
    codesign --force --timestamp=none --sign - "$bundle"
    codesign --verify --strict "$bundle"
    echo "$bundle"
fi
