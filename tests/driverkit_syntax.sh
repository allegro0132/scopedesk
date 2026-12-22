#!/bin/bash
# Parse full DriverKit paths using a previous verified build's target header.
# This command does not link a service, load a bitstream or request activation.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [[ $# != 1 || ! -f "$1/TopazTarget.h" ]];then
    echo 'Supply the input directory of an earlier verified AB build (TopazTarget.h).' >&2
    exit 2
fi
sdk=$(xcrun --sdk driverkit --show-sdk-path)
mkdir -p build
out=$(mktemp -d build/iig-syntax.XXXXXX)
for cls in PXIeProbe PXIeClient;do
    xcrun --sdk driverkit iig --def "Driver/$cls.iig" --header "$out/$cls.h" --impl "$out/$cls.iig.cpp" -- \
        -D__IIG=1 -DPXIE_TOPAZ_CLIENT=1 -x c++ -isysroot "$sdk" -std=c++17
done
# Exercise both policies without using a live tunnel ID.
cat > "$out/TopazChassis.h" <<'HEADER'
#pragma once
#define PXIE_PIN_A PXIE_ENTRY_A
#define PXIE_PIN_B PXIE_ENTRY_B
#define PXIE_PIN_BDF_A PXIE_BDF_A
#define PXIE_PIN_BDF_B PXIE_BDF_B
static constexpr unsigned char pxieChassisGUID[8]={1,2,3,4,5,6,7,8};
HEADER
for policy in -UPXIE_PIN_CHASSIS -DPXIE_PIN_CHASSIS=1; do
xcrun --sdk driverkit clang++ "$policy" -fsyntax-only -target arm64-apple-driverkit22.0 -std=c++17 \
    -isysroot "$sdk" -fno-exceptions -fno-rtti -I"$out" -I"$1" -O2 \
    -DPXIE_CHECK_FPGA=1 -DPXIE_TOPAZ_CLIENT=1 -DPXIE_SURVEY=1 -DPXIE_TOMIC=1 \
    -DPXIE_FIFO=1 -DPXIE_RESPONSE=1 -DPXIE_DMA_MAP=1 -DPXIE_DMA_LINK=1 \
    -DPXIE_DMA_WIDE=1 -DPXIE_DMA_STAMP=1 \
    Driver/PXIeProbe.cpp Driver/PXIeClient.cpp "$out/PXIeProbe.iig.cpp" "$out/PXIeClient.iig.cpp"
done
printf 'DriverKit C++ and generated interfaces parsed successfully. No loadable extension produced.\n'
