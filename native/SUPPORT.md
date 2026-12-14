# Offline soak and local support reports

Use the macOS CLI from `native/`. The [release guide](RELEASE.md) lists the reviewed binaries and prerequisites. All commands below stay local. The support report does not start, stop or repair a service. These checks leave desktop acceptance and distribution approval open.

## D · Exercise one daemon

Use a private build checkout and the reviewed arm64 executable. Keep the machine awake and allow the full interval. Use a new output directory per run.

```sh
umask 077
scratch=$(mktemp -d /private/tmp/omni-support.XXXXXXXX)
bash scripts/soak.sh "$PWD/target/release/omni-core" 15 > "$scratch/soak.json"
```

The duration is 10–120 whole minutes. The runner lowers its scheduling priority and verifies the Git inputs, executable and P15 CLI doubles. One copied Core runs for the full measurement with disposable projects, HOME, provider paths, service state and temporary files. Progress on stderr contains numeric samples. JSON on stdout is complete only after shutdown and cleanup.

Each minute runs one coordinated job with a simulated quota refusal. Task A must keep its single attempt. Task B must transfer to Backend on its second attempt. Tests and independent review must pass before human acceptance. Ten pairs of overlapping rehearsal jobs exercise pause, lost start replies, replay, history and cancellation. The first reviewed snapshot must remain unchanged across cycles. After shutdown the runner checks integrity, foreign keys, exact status counts, a single matching event per run, logged worker exits and socket cleanup.

| Exit | Interpretation |
| --- | --- |
| 0 | Full run and no growth flags |
| 1 | Completed with findings. Review the idle series and repeat under comparable conditions. |
| 2 | Invalid inputs, interruption, stall, workload failure or cleanup failure. Discard any partial output. |

Measurements include an initial idle sample, one idle sample per minute and 20 timed health requests per minute. CPU seconds, resident memory, open descriptors and threads are for the daemon alone. Timings include client IPC. The assessor compares medians for minutes 1–3 and the last three minutes. Growth above 8 MiB of RSS, one descriptor or one thread raises a finding. Coverage requires every sample within five seconds of its target and the full requested interval. A long stall can stop the workload earlier. A single pass cannot exclude intermittent failures, transient peaks or leaks over longer periods. These thresholds are investigation triggers. They are not release performance guarantees.

## E · Create a support report

Create a fresh owner-only directory. All input and output paths must be absolute. Use the physical path without symlinks. The output must be a new `.json` file outside the configured and supplied service directories.

```sh
out=$(mktemp -d /private/tmp/omni-report.XXXXXXXX)
bash scripts/support.sh --out "$out/offline.json"
bash scripts/support.sh --out "$out/summary.json" --soak "$PWD/evidence/p16/soak.json"
```

The default checks the two reviewed [release](evidence/p16/candidate.json) and [restore](evidence/p16/restore.json) report digests. `verified_offline` describes this pair only. The collector does not look up the running service or infer an installed binary from the reports. An optional soak file is limited to 64 KiB. The collector validates release and runner identities, sample types, counts, latency percentiles and cleanup, then recomputes growth findings. A local measurement file still depends on its producer. For a new candidate, review the evidence again, update the release and diagnostics pins together and regenerate the [example](evidence/p16/support.json).

An operator can request one read-only `v1.health` check against an explicitly identified, already running **test** daemon. Use the actual executable and state paths. A different copy of the same build will fail the peer check. No service mode is needed for routine offline support.

```sh
bash scripts/support.sh --out "$out/health.json" \
  --core "${TEST_CORE:?set the absolute executable path}" \
  --state "${TEST_STATE:?set the private test service directory}"
```

Both flags are required together. The collector checks the private directory and socket owner, candidate hash, architecture, macOS peer UID and executable before sending the request. It checks the response ID, protocol, version, reported PID, capabilities and active count. This assumes a trusted local OS and installation. The tool does not read the service journal, request history, probe providers or follow an automatic recovery path.

| Exit | Interpretation |
| --- | --- |
| 0 | Requested checks passed. See `not_requested` and `not_supplied` for omitted checks. |
| 1 | Report written with an incident or checks needing attention. Inspect `next_actions`. |
| 2 | Invalid invocation or output failure. Do not share any incomplete file. |

Add `--incident` with one of the following codes to flag a known problem even when health is normal. No free-form incident text is accepted.

| Incident | Operator follow-up |
| --- | --- |
| `startup` | Verify build identity, private state and owner before launching. |
| `connection` | Check the configured test service and reconnect. |
| `quota` | Review task attempts and retry policy locally. Confirm completed siblings were preserved. |
| `recovery` | Inspect the parent and its recovery child before retrying. |
| `storage` | Check disk space and permissions. Preserve the journal and pending work. |
| `performance` | Repeat the isolated soak and compare the idle series. |

On `restart_required`, let work settle, resolve storage problems and follow the [operator guide](RELEASE.md) for a controlled restart. On `identity_mismatch` or `unsafe_state`, verify the expected service before any further contact. On `invalid_evidence`, check the reviewed inputs and repeat the isolated verification.

Review the 0600 JSON manually before sharing. It includes release identifiers, status codes, selected aggregate metrics and action codes. Keep private inputs, raw logs, databases, environment, full sample traces, executable paths and prompts local. Nothing is uploaded. See [privacy limits](SECURITY-PRIVACY.md).

## Regression checks

```sh
cargo test --locked --offline --release --test release p16_offline_support
cargo test --locked --offline --release --test release p16_support_manifest
cargo test --locked --offline --release --test release p16_isolated_health_report -- --ignored
```

The first two checks exercise the assessor, input handling, privacy and recorded example. The third uses an isolated release process and a short workload. None of these replaces a timed soak.
