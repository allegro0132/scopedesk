#!/bin/bash
source "$(dirname "$0")/../swift.sh"
mkdir -p "$out/screens"/{en,zh-Hans,switch}
"${compiler[@]}" "${appSources[@]}" ScopeDesk/Tests/Render.swift -o "$out/test-Render"
"$out/test-Render" "$out/screens/switch" --language-check "$@"
for language in en zh-Hans; do
    echo "Rendering $language"
    "$out/test-Render" "$out/screens/$language" --language "$language" "$@"
done
