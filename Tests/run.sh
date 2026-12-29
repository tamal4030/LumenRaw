#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -f "$out/Checks"; rmdir "$out"' EXIT
compiler=(swiftc)
if [[ "$(uname -s)" == Darwin ]]; then
    compiler=(xcrun --sdk macosx swiftc)
fi
"${compiler[@]}" -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    Diagnostics/Measurements.swift Camera/CapturePlan.swift Export/Metadata.swift \
    Export/HEIFInspector.swift Tests/*.swift -o "$out/Checks"
"$out/Checks"
