#!/bin/bash
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
rustc --version
cargo --version
xcrun --show-sdk-path
cargo fetch --locked --target "$(rustc -vV | sed -n 's/^host: //p')"
npm ci --prefix tools --ignore-scripts --no-audit --no-fund
