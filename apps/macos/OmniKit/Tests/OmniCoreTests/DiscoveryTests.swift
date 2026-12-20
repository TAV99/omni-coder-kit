import Foundation
import Testing
@testable import OmniCore

/// Offline Lead P2 contract tests: wire payloads, capability gating, unknown states and byte limits.
@Suite struct DiscoveryTests {
    private let decoder = RPC.decoder()

    private func encodeJSON(_ value: some Encodable) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONSerialization.jsonObject(with: encoder.encode(value)) as! [String: Any]
    }

    private func health(_ methods: [String]) throws -> CoreIPC.Health {
        let list = methods.map { #""\#($0)""# }.joined(separator: ",")
        let json = #"{"protocol":1,"pid":7,"running":0,"version":"0.1.0","methods":[\#(list)]}"#
        return try decoder.decode(CoreIPC.Health.self, from: Data(json.utf8))
    }

    @Test func wireParameterFixturesMatchContractExactly() throws {
        // 1. Normal text send: exactly thread, version, key, text (no answers field).
        let textParams = RustCoreClient.DiscoverySendTextParams(
            thread: 4, version: 0, key: "send-1", text: "Support email sign-in."
        )
        let textWire = try encodeJSON(textParams)
        #expect(Set(textWire.keys) == ["thread", "version", "key", "text"])
        #expect(textWire["thread"] as? Int == 4)
        #expect(textWire["version"] as? Int == 0)
        #expect(textWire["key"] as? String == "send-1")
        #expect(textWire["text"] as? String == "Support email sign-in.")
        #expect(textWire["answers"] == nil)

        // 2. Typed answers send: separate request with thread, version, key, answers (no text field).
        let answerParams = RustCoreClient.DiscoverySendAnswersParams(
            thread: 4, version: 1, key: "answer-1",
            answers: [CoreIPC.QuestionAnswer(id: "methods", selected: ["email"])]
        )
        let answerWire = try encodeJSON(answerParams)
        #expect(Set(answerWire.keys) == ["thread", "version", "key", "answers"])
        #expect(answerWire["thread"] as? Int == 4)
        #expect(answerWire["version"] as? Int == 1)
        #expect(answerWire["key"] as? String == "answer-1")
        #expect(answerWire["text"] == nil)
        let answers = try #require(answerWire["answers"] as? [[String: Any]])
        #expect(answers.count == 1 && answers[0]["id"] as? String == "methods")
        #expect(answers[0]["selected"] as? [String] == ["email"])
        #expect(answers[0]["text"] == nil && answers[0]["other"] == nil)

        // 3. Cancel: pending version alone with thread ID.
        let cancelParams = RustCoreClient.DiscoveryCancelParams(thread: 4, version: 2)
        let cancelWire = try encodeJSON(cancelParams)
        #expect(Set(cancelWire.keys) == ["thread", "version"])
        #expect(cancelWire["thread"] as? Int == 4 && cancelWire["version"] as? Int == 2)

        // 4. Open omits unused model field; list and read omit unused optional cursors.
        let openWire = try encodeJSON(RustCoreClient.DiscoveryOpenParams(
            project: "/fixture/project", provider: .codex, model: nil, effort: nil, key: "open-1"
        ))
        #expect(Set(openWire.keys) == ["project", "provider", "key"])
        let listWire = try encodeJSON(RustCoreClient.DiscoveryListParams(
            project: "/fixture/project", before: nil, query: nil, archived: nil
        ))
        #expect(Set(listWire.keys) == ["project"])
        let readWire = try encodeJSON(RustCoreClient.DiscoveryReadParams(
            thread: 4, before: nil, limit: nil
        ))
        #expect(Set(readWire.keys) == ["thread"])
    }

    @Test func capabilitiesGateEachDiscoveryMethodIndividually() throws {
        let all = [
            "v1.discovery_open", "v1.discovery_list", "v1.discovery_read",
            "v1.discovery_send", "v1.discovery_cancel"
        ]
        #expect(RustCoreClient.supportsDiscovery(try health(all)))
        #expect(!RustCoreClient.supportsDiscovery(try health(["v1.health", "v1.start"])))

        for omitted in all {
            let partial = try health(all.filter { $0 != omitted })
            #expect(!RustCoreClient.supportsDiscovery(partial))
            #expect(RustCoreClient.supportsDiscoveryOpen(partial) == (omitted != "v1.discovery_open"))
            #expect(RustCoreClient.supportsDiscoveryList(partial) == (omitted != "v1.discovery_list"))
            #expect(RustCoreClient.supportsDiscoveryRead(partial) == (omitted != "v1.discovery_read"))
            #expect(RustCoreClient.supportsDiscoverySend(partial) == (omitted != "v1.discovery_send"))
            #expect(RustCoreClient.supportsDiscoveryCancel(partial) == (omitted != "v1.discovery_cancel"))
        }
    }

    @Test func unknownStateIsPreservedAsReadOnlyAndBlocksP3Handoff() throws {
        let raw = #"""
        {
          "approved": false,
          "archived": false,
          "assembly": null,
          "design": null,
          "entries": [
            {
              "at": 1700000000,
              "input": {"text": "hello"},
              "op": "discovery_send",
              "output": null,
              "run_id": null,
              "state": "future_server_state",
              "version": 1
            }
          ],
          "has_chat": true,
          "model": "",
          "next_before": null,
          "origin": null,
          "pending": false,
          "project": "/fixture/project",
          "provider": "codex",
          "questions": null,
          "run_id": null,
          "runs": [],
          "thread": 9,
          "title": null,
          "version": 1
        }
        """#
        let snapshot = try decoder.decode(CoreIPC.DiscoverySnapshot.self, from: Data(raw.utf8))
        #expect(snapshot.thread == 9 && snapshot.version == 1)
        #expect(snapshot.entries.first?.state == "future_server_state")
        #expect(snapshot.entries.first?.isUnknownState == true)
        #expect(snapshot.hasUnknownState && snapshot.isReadOnly)
        #expect(snapshot.handoff == nil)
        #expect(DiscoveryText.state("future_server_state").contains("chỉ đọc"))
    }

    @Test func utf8ByteBoundAccepts8192AndRejects8193() throws {
        // 2,730 * 3-byte 'ệ' (8,190 bytes) + "ab" (2 bytes) = 8,192 UTF-8 bytes.
        let exact = String(repeating: "ệ", count: 2730) + "ab"
        let over = exact + "c"
        #expect(exact.utf8.count == 8192)
        #expect(over.utf8.count == 8193)
        #expect(RustCoreClient.fitsDiscoveryText(exact))
        #expect(!RustCoreClient.fitsDiscoveryText(over))
        #expect(!RustCoreClient.fitsDiscoveryText("   \n\t  "))
        #expect(!RustCoreClient.fitsDiscoveryText("bad\0text"))
    }

    @Test func p3HandoffRequiresSettledThreadWithResolvedQuestions() throws {
        func makeSnapshot(pending: Bool, hasChat: Bool, withQuestions: Bool, archived: Bool = false) throws -> CoreIPC.DiscoverySnapshot {
            let q = withQuestions
                ? #"[{"id":"m","type":"text","label":"Details?","required":true}]"#
                : "null"
            let raw = #"""
            {
              "approved": false, "archived": \#(archived), "assembly": null, "design": null,
              "entries": [], "has_chat": \#(hasChat), "model": "gpt", "next_before": null,
              "origin": null, "pending": \#(pending), "project": "/fixture/project",
              "provider": "codex", "questions": \#(q), "run_id": null, "runs": [],
              "thread": 3, "title": null, "version": 2
            }
            """#
            return try decoder.decode(CoreIPC.DiscoverySnapshot.self, from: Data(raw.utf8))
        }

        #expect(try makeSnapshot(pending: true, hasChat: true, withQuestions: false).handoff == nil)
        #expect(try makeSnapshot(pending: false, hasChat: false, withQuestions: false).handoff == nil)
        #expect(try makeSnapshot(pending: false, hasChat: true, withQuestions: true).handoff == nil)
        #expect(try makeSnapshot(pending: false, hasChat: true, withQuestions: false, archived: true).handoff == nil)

        let ready = try makeSnapshot(pending: false, hasChat: true, withQuestions: false)
        #expect(ready.handoff == CoreIPC.DiscoveryHandoff(
            project: "/fixture/project", thread: 3, version: 2, provider: .codex, model: "gpt"
        ))
    }
}

/// Core plans a discovery thread only with a preset whose Lead keeps the thread's CLI and model.
@Suite struct DiscoveryLeadRequirementTests {
    @Test func aLeadKeepsTheThreadCLIAndModel() {
        let lead = CoreIPC.LeadRequirement(provider: .codex, model: "gpt")
        var agent = CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex)
        #expect(!agent.keeps(lead))
        agent.model = "gpt"
        #expect(agent.keeps(lead))
        agent.provider = .claude
        #expect(!agent.keeps(lead))
        var worker = CoreIPC.Agent(name: "Worker", role: .worker, provider: .codex)
        worker.model = "gpt"
        #expect(!worker.keeps(lead))
    }

    @Test func aMissingModelMatchesTheCLIDefault() {
        let lead = CoreIPC.LeadRequirement(provider: .claude, model: "")
        #expect(CoreIPC.Agent(name: "Lead", role: .lead, provider: .claude).keeps(lead))
        var agent = CoreIPC.Agent(name: "Lead", role: .lead, provider: .claude)
        agent.model = ""
        #expect(agent.keeps(lead))
    }

    @Test func theRequirementNamesTheCLIAndModel() {
        let named = DiscoveryText.leadRequirement(.init(provider: .codex, model: "gpt"))
        #expect(named.contains(DiscoveryText.provider(.codex)) && named.contains("“gpt”"))
        #expect(DiscoveryText.leadRequirement(.init(provider: .claude, model: "")).contains("mặc định của CLI"))
    }
}

/// Core develops a discovery plan only with an editor whose files match the test's language.
@Suite struct DiscoveryDevelopTeamTests {
    private func worker(_ permission: CoreIPC.Permission, scope: String? = nil) -> CoreIPC.Agent {
        var agent = CoreIPC.Agent(name: "Worker", role: .worker, provider: .claude, permission: permission)
        agent.scope = scope
        return agent
    }

    @Test func aTeamNeedsAnEditor() {
        let issue = DiscoveryText.developIssue(team: [worker(.prompt)], test: "test.js")
        #expect(issue?.contains("quyền “sửa”") == true)
    }

    @Test func anEditorNeedsAFileInTheTestLanguage() {
        #expect(DiscoveryText.developIssue(team: [worker(.edit)], test: "test.js")?.contains("Tệp chính") == true)
        #expect(DiscoveryText.developIssue(team: [worker(.edit, scope: "src/sum.py")], test: "test.js") != nil)
        #expect(DiscoveryText.developIssue(team: [worker(.edit, scope: "Test.js")], test: "test.js") != nil)
        #expect(DiscoveryText.developIssue(team: [worker(.edit, scope: "src/sum.mjs")], test: "test.js") == nil)
    }

    @Test func theTestMustBeASupportedLanguage() {
        #expect(DiscoveryText.developIssue(team: [worker(.edit, scope: "a.js")], test: "test.txt") != nil)
        #expect(DiscoveryText.sourceLanguage("src/app.tsx") == "TypeScript")
        #expect(DiscoveryText.sourceLanguage("tests/it.rs") == "Rust")
    }
}
