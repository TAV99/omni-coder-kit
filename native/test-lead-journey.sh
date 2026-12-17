#!/bin/bash
# Core-only rehearsal. A passing journey does not establish desktop coverage.
set -euo pipefail
if [[ $# -ne 0 ]]; then
    echo 'Usage: bash native/test-lead-journey.sh' >&2
    exit 2
fi
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
revision=$(git rev-parse HEAD)
before=$(git status --porcelain)
test_name=readiness::journey::from_discovery_to_human_decision
result=$(cargo test --locked --offline --release --target-dir "$PWD/target" --test e2e \
    -- --exact "$test_name" --show-output) || {
    echo "Lead journey failed. Inspect the focused Cargo test $test_name locally." >&2
    exit 1
}
# A missing Cargo filter can still exit successfully.
if [[ $(grep -c '^OMNI_LEAD_JOURNEY ' <<<"$result") != 1 ]] ||
   ! grep -q '^test result: ok\. 1 passed; 0 failed; 0 ignored;' <<<"$result"; then
    echo 'Expected one passing Lead journey and one cleanup receipt.' >&2
    exit 1
fi
after=$(git status --porcelain)
if [[ $(git rev-parse HEAD) != "$revision" || $before != "$after" ]]; then
    echo 'Checkout status changed during rehearsal. Verify the build before recording results.' >&2
    exit 1
fi
state=clean
if [[ -n $before ]]; then state=modified; fi
printf 'Core-only rehearsal %s (%s)\n' "$revision" "$state"
printf 'macOS %s (%s) %s\n' "$(sw_vers -productVersion)" "$(sw_vers -buildVersion)" "$(uname -m)"
rustc -V
cargo -V
node --version
grep '^OMNI_LEAD_JOURNEY ' <<<"$result"
