#!/bin/bash
source "$(dirname "$0")/../swift.sh"
mkdir -p "$out/screens"
"${compiler[@]}" "${appSources[@]}" ScopeDesk/Tests/Render.swift -o "$out/test-Render"
"$out/test-Render" "$out/screens"
