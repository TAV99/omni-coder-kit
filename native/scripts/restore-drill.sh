#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
exec /usr/bin/python3 -I -B scripts/release.py restore "$@"
