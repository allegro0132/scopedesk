# Sourced only by the optional dual-card PXIeHost build. Keep the service
# and all CLI dispatch for MCP outside the DriverKit client process.
source ScopeDesk/swift.sh
swiftFlags+=(-D PXIE_NATIVE_DESK -swift-version 5 -warnings-as-errors)
for src in "${appSources[@]}" ScopeDesk/App/Main.swift ScopeDesk/Native/{SD200Native,ClockSession}.swift; do
    case "$src" in
        -import-objc-header|Shared/Headers/PXIeSupport.h) continue ;;
    esac
    case " ${hostSources[*]} " in
        *" $src "*) continue ;;
    esac
    hostSources+=("$src")
done

