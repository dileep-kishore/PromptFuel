#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:?choose core, parity, isolation, shell or layout}
stage=${2:-dist/noctalia}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
test_swift() {
    swift test -j "${PROMPTFUEL_BUILD_JOBS:-3}" --disable-xctest --enable-swift-testing "$@" 2>&1 | tee "$work/swift.log"
    if ! grep -Eq 'Test run with [1-9][0-9]* tests? .*passed' "$work/swift.log"; then
        echo 'Swift Testing did not report a nonempty passing suite.' >&2
        return 1
    fi
}
case "$mode" in
    core)
        python3 -IB -m unittest discover -s Tests/ProjectorChecks
        test_swift
        ;;
    parity)
        export PROMPTFUEL_PARITY_OUTPUT="$work/projected.json"
        test_swift --filter NoctaliaParityTests
        test -s "$PROMPTFUEL_PARITY_OUTPUT"
        lua Tests/Noctalia/ui.lua "$PROMPTFUEL_PARITY_OUTPUT" Tests/NoctaliaParity/current.json
        ;;
    isolation)
        python3 -IB Tests/NoctaliaIsolation/https-fixture.py "$stage/bin/promptfuel-noctalia"
        python3 -IB Tests/NoctaliaIPC/check_transport.py "$stage/bin/promptfuel-noctalia"
        ;;
    shell)
        noctalia plugins lint Plugins/Noctalia/promptfuel
        lua Tests/Noctalia/ui.lua
        Tests/NoctaliaChecks/session.sh shell "$stage"
        ;;
    layout)
        python3 -IB -m unittest discover -s Tests/NoctaliaChecks -p 'test_layout.py'
        Tests/NoctaliaChecks/session.sh layout
        ;;
    *) echo "Unknown check: $mode" >&2; exit 64 ;;
esac
