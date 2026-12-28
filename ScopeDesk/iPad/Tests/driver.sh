#!/bin/bash
# Compile the acquisition DEXT interfaces with isolated test declarations.
# No linker, firmware, real device identifiers, PCI scan or device writes.
set -euo pipefail
source "$(dirname "$0")/../sources.sh"
mkdir -p "$ipadOut"
out=$(mktemp -d "$ipadOut/driver-test.XXXXXX")
sdk=$(xcrun --sdk driverkit --show-sdk-path)
cat > "$out/TopazTarget.h" <<'HEADER'
#pragma once
#define PXIE_HOST_APP "TESTS00000.test.invalid"
#define PXIE_TEAM "TESTS00000"
#define PXIE_ENTRY_A 10ULL
#define PXIE_ENTRY_B 11ULL
#define PXIE_BDF_A 0x100u
#define PXIE_BDF_B 0x200u
#define PXIE_ALLOW_A 1
#define PXIE_ALLOW_B 1
HEADER
cat > "$out/TopazChassis.h" <<'HEADER'
#pragma once
#define PXIE_PIN_A 10ULL
#define PXIE_PIN_B 11ULL
#define PXIE_PIN_BDF_A 256u
#define PXIE_PIN_BDF_B 512u
static constexpr unsigned char pxieChassisGUID[8]={1,2,3,4,5,6,7,8};
HEADER
for cls in PXIeProbe PXIeClient; do
    xcrun --sdk driverkit iig --def "Driver/$cls.iig" --header "$out/$cls.h" --impl "$out/$cls.iig.cpp" -- \
        -D__IIG=1 -DPXIE_TOPAZ_CLIENT=1 -x c++ -isysroot "$sdk" -std=c++17
done
flags=()
for flag in "${clientFlags[@]}"; do
    case "$flag" in
        -D|PXIE_NATIVE_DESK|PXIE_TOPAZ_A|PXIE_TOPAZ_B) ;;
        *) flags+=("-D$flag=1") ;;
    esac
done
xcrun --sdk driverkit clang++ -fsyntax-only -target arm64-apple-driverkit23.0 -std=c++17 \
    -isysroot "$sdk" -fno-exceptions -fno-rtti -I"$out" -O2 \
    -DPXIE_IPAD=1 -DPXIE_CHECK_FPGA=1 -DPXIE_PIN_CHASSIS=1 "${flags[@]}" \
    Driver/PXIeProbe.cpp Driver/PXIeClient.cpp "$out/PXIeProbe.iig.cpp" "$out/PXIeClient.iig.cpp"
echo "iPad DriverKit capture sources and IIG interfaces passed syntax checks."
