#!/bin/bash
# Standalone build, no entitlements, extension installation or external dependencies.
source "$(dirname "$0")/swift.sh"
case "${1:-}" in
    ""|--mcp-only) ;;
    *) echo "Usage: bash ScopeDesk/build.sh [--mcp-only]" >&2; exit 2 ;;
esac
"${compiler[@]}" -O -whole-module-optimization "${server[@]}" -o "$out/scopedesk-mcp"
echo "$out/scopedesk-mcp"
