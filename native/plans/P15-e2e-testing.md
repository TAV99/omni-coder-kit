# P15 · End-to-End Integration Testing

The milestone has three separate evidence gates. A passing Core suite qualifies the Rust implementation for adapter comparison. Combined release readiness requires the Swift and application results as well.

| Plan | Start condition | Owner and evidence |
| --- | --- | --- |
| [P15A · Core E2E](P15A-core-e2e.md) | Rust P0–P14 available | Core agent runs isolated release CLI and IPC scenarios three times. Publish normalized observations. |
| [P15B · Contract integration](P15B-contract-integration.md) | Each matching Swift feature becomes available | Desktop and Core owners compare the same scenarios incrementally. This can run alongside P15A. |
| [P15C · Full application](P15C-full-application.md) | SwiftUI through P14 and matching P15A/B results | Desktop owner verifies the full macOS journey, then records separately authorized live CLI evidence. |

**P15A and P15B complete.** [Verified builds and outcomes](../P15.md#p15b-adapter-results) qualify for [offline application testing](P15C-full-application.md#swiftui-agent-prompt). Record GUI, accessibility and live results separately.

## Shared rules

- Use the same scenario names, [IPC contract](../IPC.md) and [architecture](../ARCHITECTURE.md) across clients. Normalize volatile IDs, paths and times while preserving identity, causal order, attempts, human decisions and evidence.
- Use disposable projects, private service directories and deterministic provider doubles for offline checks. Keep failure controls outside production IPC. No real integration or publication.
- Record the Core build and desktop revision separately. Mark missing suites, untested live behavior and mismatches explicitly. Fix failures in the owning worktree. Rerun affected comparisons before sign-off.
- Keep the Rust agent on CLI only. The SwiftUI agent owns OmniKit and application testing.

[P14](P14-memory-context.md) ← [Roadmap](../ROADMAP.md) → [P16](P16-production-readiness.md)
