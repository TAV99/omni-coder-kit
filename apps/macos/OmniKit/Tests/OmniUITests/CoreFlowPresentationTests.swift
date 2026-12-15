import Foundation
@testable import OmniCore
import Testing
@testable import OmniUI

/// Presentation of Core-only state. No service runs; snapshots follow native/IPC.md.
@MainActor
struct CoreFlowPresentationTests {
    @Test func everyRunStatusHasAWordAndOnlyWaitingStatesAreOrange() {
        let statuses = ["running", "paused", "cancelling", "interrupted", "failed", "cancelled", "awaiting_human", "rejected", "integrated", "disconnected"]
        let shown = statuses.map { RunStatus($0) }
        #expect(Set(shown.map(\.title)).count == statuses.count)
        #expect(shown.filter { $0.tone == .attention }.map(\.title) == ["Bị ngắt", "Chờ bạn"])
        #expect(RunStatus("integrated").tone == .evidence)
        #expect(RunStatus("future_status").title == "future_status")
    }

    @Test func planChangesListAddedThenRemovedThenChanged() {
        let plan = PlanProposal(version: 3, reviewer: "QA", tasks: [], added: ["c"], removed: ["d"], changed: ["b"], previousVersion: 2)
        #expect(PlanChangeSummary.make(plan).map { "\($0.word) \($0.id)" } == ["Thêm c", "Bỏ d", "Sửa b"])
    }

    @Test func presetNamesFollowCoreRules() {
        #expect(CoreTeamView.validName("Squad web_2"))
        #expect(!CoreTeamView.validName(" Lead"))
        #expect(!CoreTeamView.validName("a/b"))
        #expect(!CoreTeamView.validName(String(repeating: "x", count: 81)))
    }

    @Test func modesExplainWhatTheyAllow() {
        #expect(DesktopMode.allCases.map(\.title) == ["Diễn tập", "Live", "Phát triển", "Điều phối"])
        #expect(DesktopMode.allCases.filter(\.needsTest) == [.develop, .coordinate])
        #expect(DesktopMode.allCases.filter(\.allowsSharedFiles) == [.coordinate])
    }

    private func store(_ snapshot: String, manifest: CoreIPC.Manifest? = nil, evidence: CoreIPC.TestEvidence? = nil) throws -> RunStore {
        let decoded = try RPC.decoder().decode(CoreIPC.Snapshot.self, from: Data(snapshot.utf8))
        var store = RunStore()
        let state = Projection().render(decoded, manifest: manifest, files: [], evidence: evidence, problem: nil)
        store.apply(CoreEvent(seq: 1, at: Date(), payload: .desktop(state: state, entries: [])))
        return store
    }

    private static let team = #"[{"name":"Lead","role":"lead","provider":"codex","connection":"cli","permission":"prompt"},{"name":"W","role":"worker","provider":"claude","connection":"cli","permission":"prompt"},{"name":"QA","role":"reviewer","provider":"codex","connection":"cli","permission":"prompt"}]"#

    @Test func rehearsalIsNeverTestEvidence() throws {
        let store = try store(#"{"run":{"id":1,"key":"k","project":"/p","goal":"G","status":"awaiting_human","phase":"accept","started":1800000000,"team":\#(Self.team),"rehearsal":true,"output":"Rehearsal"},"graph":null,"through_seq":0}"#)
        let chain = EvidenceChain(store)
        #expect(chain.items[3].status == "Không áp dụng" && !chain.items[3].hasEvidence)
        #expect(store.desktop?.textResult == "Rehearsal")
    }

    @Test func candidateEvidenceNamesTheReviewedDigest() throws {
        let manifest = try RPC.decoder().decode(CoreIPC.Manifest.self, from: Data(#"{"id":2,"digest":"abcdef0123456789","files":[{"path":"a.js","created":false}]}"#.utf8))
        let evidence = try RPC.decoder().decode(CoreIPC.TestEvidence.self, from: Data(#"{"test":"t.js","digest":"tested","report":"passed count 1","base":{}}"#.utf8))
        let store = try store(#"{"run":{"id":2,"key":"k","project":"/p","goal":"G","status":"awaiting_human","phase":"accept","started":1800000000,"test":"t.js","team":\#(Self.team),"rehearsal":false},"graph":null,"through_seq":0}"#,
                              manifest: manifest, evidence: evidence)
        let chain = EvidenceChain(store)
        #expect(chain.items[0].title == "Ứng viên" && chain.items[0].detail.contains("abcdef012345"))
        #expect(chain.items[3].status == "Đạt" && chain.items[3].detail.contains("t.js"))
        #expect(chain.items[2].status == "Chưa có")
        #expect(store.desktop?.run.stage == .accept)
    }
}

@Suite struct CoreExtensionsPinTests {
    private func entry(skills: [String], current: [String: String], issues: [String] = []) throws -> CoreIPC.Extensions.AgentInventory {
        let object: [String: Any] = ["role": "lead", "provider": "codex", "model": "", "skills": skills,
                                     "skill_pins": current, "bytes": 10, "ready": issues.isEmpty, "issues": issues]
        let json = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(CoreIPC.Extensions.AgentInventory.self, from: json)
    }

    @MainActor @Test func pinsOnlyACompleteReadySelectionThatIsNotPinnedYet() throws {
        let ready = try entry(skills: ["a", "b"], current: ["a": "1", "b": "2"])
        #expect(CoreExtensionsView.pins(for: ready, saved: [:]) == ["a": "1", "b": "2"])
        // A saved pin is never replaced in one step: remove it first, then pin again.
        #expect(CoreExtensionsView.pins(for: ready, saved: ["a": "0", "b": "2"]) == nil)
        let missing = try entry(skills: ["a", "b"], current: ["a": "1"], issues: ["unavailable"])
        #expect(CoreExtensionsView.pins(for: missing, saved: [:]) == nil)
    }

    @MainActor @Test func byteLimitPickerKeepsARepeatedRunsOwnSize() {
        #expect(ExecutionPolicySection.byteChoices(keeping: nil) == ExecutionPolicySection.byteLimits)
        #expect(ExecutionPolicySection.byteChoices(keeping: 65_536) == ExecutionPolicySection.byteLimits)
        #expect(ExecutionPolicySection.byteChoices(keeping: 1024) == [1024, 16_384, 32_768, 65_536, 131_072, 262_144])
        #expect(ExecutionPolicySection.byteChoices(keeping: 40_000).filter { $0 == 40_000 }.count == 1)
    }
}
