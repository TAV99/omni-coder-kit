#!/bin/bash
# Build and launch the desktop and Core from the same checkout.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$PATH"
if [[ $# -eq 0 || ( $# -eq 1 && $1 == --check ) ]]; then
    cargo build --release --locked --offline --bin omni-core --jobs 2 --target-dir "$PWD/target"
    /usr/bin/xcodebuild -quiet -project ../apps/macos/OmniNative.xcodeproj -scheme OmniNative \
        -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
        -derivedDataPath "$PWD/target/desktop" -disableAutomaticPackageResolution \
        -skipPackageUpdates -jobs 2 CODE_SIGNING_ALLOWED=NO build
fi
exec /usr/bin/python3 -I -B scripts/launcher.py "$@"
