#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -eq 0 ]]; then
  /usr/bin/python3 -IB -m unittest discover -s Tests/ProjectorChecks
fi
testing_plugin="$(xcode-select -p)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
options=(--disable-xctest --enable-swift-testing)
if [[ -f "$testing_plugin" ]]; then
  options+=(-Xswiftc -load-plugin-library -Xswiftc "$testing_plugin")
fi
exec swift test "${options[@]}" "$@"
