#!/bin/bash
set -euo pipefail
umask 022
cd "$(dirname "$0")/.."
exec /usr/bin/python3 -I -B scripts/beta.py "$@"
