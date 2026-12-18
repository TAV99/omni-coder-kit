#!/bin/bash
# The Swift and Rust source trees may be in separate Git worktrees.
set -euo pipefail
native=$(cd "$(dirname "$0")" && pwd -P)
phase=
case "${1:-}" in
    --require-p2|--require-p3|--require-p4|--require-i3|--require-i4b) phase=$1; shift ;;
esac
kit=${1:-"$native/../apps/macos/OmniKit"}
if [[ $# -gt 1 || $kit == -* || ! -f "$kit/Tests/OmniCoreTests/RustContractTests.swift" ]]; then
    echo 'Usage: bash native/test-swift-contract.sh [--require-p2|--require-p3|--require-p4|--require-i3|--require-i4b] [/path/to/apps/macos/OmniKit]' >&2
    exit 2
fi
kit=$(cd "$kit" && pwd -P)
export PATH="$HOME/.cargo/bin:$PATH"
check="$native/tests/support/swift_contract.py"
set -- inputs "$native"
if [[ $phase == --require-i3 || $phase == --require-i4b ]]; then
    set -- "$@" "$phase"
fi
/usr/bin/python3 -B "$check" "$@"

scratch=$(mktemp -d /private/tmp/omni-contract.XXXXXXXX)
daemon=
cleanup() {
    if [[ -n "$daemon" ]]; then
        kill "$daemon" 2>/dev/null || true
        wait "$daemon" 2>/dev/null || true
    fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Run the same delivery case as P15A. Rust prepares the private historical
# receipt and restores the original base before handing off a stopped fixture.
cd "$native"
OMNI_P15_DELIVERY_PARENT="$scratch" cargo test --locked --release --target-dir "$native/target" \
    --test e2e p15_delivery -- --exact
homes=("$scratch"/delivery-*)
if [[ ${#homes[@]} -ne 1 || ! -f "${homes[0]}/state/core.sqlite3" ]]; then
    echo 'Expected one prepared P15 delivery fixture' >&2
    exit 1
fi
export OMNI_CONTRACT_DELIVERY="${homes[0]}"
core="$native/target/release/omni-core"
shasum -a 256 "$core"

# The existing Swift tests resolve target/debug/omni-core. Give them a
# temporary view of the release binary without changing either build tree.
export OMNI_CONTRACT_NATIVE="$scratch/native"
mkdir -p "$OMNI_CONTRACT_NATIVE/target/debug"
ln -s "$core" "$OMNI_CONTRACT_NATIVE/target/debug/omni-core"
ln -s "$native/tests" "$OMNI_CONTRACT_NATIVE/tests"
ln -s "$native/examples" "$OMNI_CONTRACT_NATIVE/examples"

(
    cd "$OMNI_CONTRACT_DELIVERY"
    exec /usr/bin/env -i HOME="$PWD" PATH="$PWD/.local/bin" TMPDIR="$PWD/tmp" \
        OMNI_NATIVE_HOME="$PWD/state" "$core" serve
) &
daemon=$!
export OMNI_CONTRACT_DELIVERY_PID="$daemon"
/usr/bin/python3 -B "$check" ready "$core"

cd "$kit"
# The quota suite sets a four-second reset before plan approval. Run it
# without competing CLI fixtures, then validate both reports together.
quota_suite='OmniCoreTests[.]RustQuotaTests'
swift test --filter "$quota_suite" --xunit-output "$scratch/results-quota.xml"
set -- --skip-build --filter 'IPCContractTests|Rust[A-Za-z]+Tests' --skip "$quota_suite" \
    --xunit-output "$scratch/results.xml"
if [[ $phase == --require-i3 || $phase == --require-i4b ]]; then
    set -- "$@" --event-stream-output-path "$scratch/worker-events.jsonl"
fi
swift test "$@"
/usr/bin/python3 -B "$check" restored "$core"
set -- results "$scratch" "$kit"
if [[ -n $phase ]]; then
    set -- "$@" "$phase"
fi
/usr/bin/python3 -B "$check" "$@"
