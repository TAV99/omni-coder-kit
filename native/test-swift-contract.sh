#!/bin/bash
# The Swift and Rust source trees may be in separate Git worktrees.
set -euo pipefail
native=$(cd "$(dirname "$0")" && pwd -P)
kit=${1:-"$native/../apps/macos/OmniKit"}
if [[ ! -f "$kit/Tests/OmniCoreTests/RustContractTests.swift" ]]; then
    echo 'Usage: bash native/test-swift-contract.sh /path/to/apps/macos/OmniKit' >&2
    exit 2
fi
export PATH="$HOME/.cargo/bin:$PATH"
cargo build --locked --manifest-path "$native/Cargo.toml" --target-dir "$native/target" --bin omni-core
export OMNI_CONTRACT_NATIVE="$native"
cd "$kit"
swift test --filter 'IPCContractTests|RustContractTests|RustWindowTests'
