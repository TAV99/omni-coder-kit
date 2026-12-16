#!/bin/bash
# Run a single, disposable Lead fixture using the same offline harness as P15.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
case "${1:-}" in
    discovery|design-review|team-assembly|worker-questions|quota-recovery) ;;
    *) echo 'Usage: native/dev-sandbox.sh {discovery|design-review|team-assembly|worker-questions|quota-recovery} [--check | --seconds 1..3600]' >&2
       exit 2 ;;
esac
scenario=$1
shift
seconds=600
case "$#:${1:-}" in
    0:) ;;
    1:--check) seconds=0 ;;
    2:--seconds)
        if [[ ! $2 =~ ^[1-9][0-9]{0,3}$ || $2 -gt 3600 ]]; then
            echo 'Expected a lifetime of 1 to 3600 seconds' >&2
            exit 2
        fi
        seconds=$2 ;;
    *) echo 'Expected --check or --seconds 1..3600' >&2
       exit 2 ;;
esac

# Keep terminal signals away from cargo and the Rust test until Fixture::drop
# has reaped the daemon. A missing test filter must fail even if cargo exits 0.
exec /usr/bin/python3 -B - "$scenario" "$seconds" "${SDKROOT+x}" "${CPATH+x}" <<'PY'
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

scenario, seconds, had_sdk, had_cpath = sys.argv[1:]
# Apple's Python launcher can add SDKROOT and CPATH and invalidate the Cargo C build.
if not had_sdk:
    os.environ.pop("SDKROOT", None)
if not had_cpath:
    os.environ.pop("CPATH", None)
with tempfile.TemporaryDirectory(prefix="lead-") as control:
    live = Path(control) / "live"
    live.touch()

    def stop(*_):
        live.unlink(missing_ok=True)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    env = dict(os.environ, OMNI_SANDBOX_SCENARIO=scenario,
               OMNI_SANDBOX_SECONDS=seconds, OMNI_SANDBOX_LIVE=str(live))
    args = ["cargo", "test", "--locked", "--offline", "--release", "--test", "e2e",
            "--", "--ignored", "--exact", "readiness::developer_sandbox", "--nocapture"]
    ready = False
    with subprocess.Popen(args, env=env, start_new_session=True,
                          stdout=subprocess.PIPE, text=True) as process:
        try:
            for line in process.stdout:
                if line.startswith("OMNI_READY "):
                    info = json.loads(line.split(" ", 1)[1])
                    if info["scenario"] != scenario or ready:
                        raise SystemExit("Unexpected sandbox identity")
                    ready = True
                    print(json.dumps(info), flush=True)
                else:
                    print(line, file=sys.stderr, end="")
        finally:
            stop()
        if process.wait():
            raise SystemExit("Sandbox failed")
        if not ready:
            raise SystemExit("Sandbox did not report readiness")
PY
