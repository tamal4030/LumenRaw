#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -f "$out/Checks" "$out/Signals" "$out/signal.log"; rmdir "$out"' EXIT
compiler=(swiftc)
if [[ "$(uname -s)" == Darwin ]]; then
    compiler=(xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx15.0")
fi
ulimit -c 0
clang -Wall -Wextra -Werror Diagnostics/CrashSignals.c Tests/SignalChecks.c -o "$out/Signals"
"$out/Signals" "$out/signal.log"
"${compiler[@]}" -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    Diagnostics/Measurements.swift Diagnostics/LogStore.swift Camera/CapturePlan.swift Camera/ExposurePlan.swift \
    Processing/BayerCalibration.swift Processing/SensorSamples.swift Processing/LosslessPrefix.swift Export/Metadata.swift \
    Export/GainMap.swift Export/HEIFInspector.swift Tests/*.swift -o "$out/Checks"
"$out/Checks"
