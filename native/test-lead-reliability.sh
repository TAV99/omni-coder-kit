#!/bin/bash
# Offline, disposable macOS fixtures only. Stdout is a single JSON report.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
exec /usr/bin/nice -n 12 /usr/bin/python3 -I -B scripts/lead_reliability.py "$@"
