#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -f "$out/Checks" "$out/ABI" "$out/crc.o" "$out/Long.air" "$out/Pro.air" "$out/Signals" "$out/signal.log"; rmdir "$out"' EXIT
compiler=(swiftc)
if [[ "$(uname -s)" == Darwin ]]; then
    compiler=(xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx15.0")
fi
ulimit -c 0
python3 -B Tests/phase2_host.py
python3 -B Tests/build12_host.py
clang -std=c11 -fno-fast-math -Wall -Wextra -Werror -c Processing/CheckpointCRC.c -o "$out/crc.o"
clang -std=c11 -fno-fast-math -Wall -Wextra -Werror Tests/ABI.c "$out/crc.o" -o "$out/ABI"
"$out/ABI"
if [[ "$(uname -s)" == Darwin ]]; then
    # Both translation units include the shared production Bayer header.
    xcrun -sdk iphoneos metal -Werror -fno-fast-math -c Metal/Demosaic.metal -o "$out/Pro.air"
    xcrun -sdk iphoneos metal -Werror -fno-fast-math -c Metal/LongExpShaders.metal -o "$out/Long.air"
fi
clang -fno-fast-math -Wall -Wextra -Werror Diagnostics/CrashSignals.c Tests/SignalChecks.c -o "$out/Signals"
"$out/Signals" "$out/signal.log"
"${compiler[@]}" -O -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -import-objc-header Tests/Host.h "$out/crc.o" Camera/LongExpTypes.swift Motion/GyroPath.swift \
    Diagnostics/USBCommand.swift Diagnostics/ReadoutTrace.swift Diagnostics/PhotonTransfer.swift Diagnostics/Measurements.swift Diagnostics/LogStore.swift Camera/CapturePlan.swift Camera/ExposurePlan.swift \
    Processing/BayerCalibration.swift Processing/SensorSamples.swift Processing/LosslessPrefix.swift Export/Metadata.swift \
    Export/GainMap.swift Export/HEIFInspector.swift Tests/*.swift -o "$out/Checks"
"$out/Checks"
