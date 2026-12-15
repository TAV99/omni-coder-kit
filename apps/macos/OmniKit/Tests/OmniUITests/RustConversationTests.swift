import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// P7 against a disposable Core. Rehearsal runs answer with a fixed message and prompt no model.
@MainActor
struct RustConversationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func conversationSendsOnceAndSurvivesRestart() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let base = URL(filePath: "/private/tmp").appendingPathComponent("chat-" + UUID().uuidString)
        let home = base.appendingPathComponent("core")
        let other = base.appendingPathComponent("other")
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        func serve() throws -> Process {
            let service = Process()
            service.executableURL = root.appendingPathComponent("target/debug/omni-core")
            service.arguments = ["serve"]
            service.environment = ["HOME": base.path, "OMNI_NATIVE_HOME": home.path]
            try service.run()
            return service
        }
        func connect() async throws -> RustCoreClient {
            for _ in 0..<150 {
                if let client = try? await RustCoreClient.connect(home: home) { return client }
                try await Task.sleep(for: .milliseconds(40))
            }
            return try await RustCoreClient.connect(home: home)
        }
        var service = try serve()
        defer { await service.stop() }
        let client = try await connect()
        #expect(client.health.supports("v1.chat") && client.health.supports("v1.conversation"))
        try await client.saveTeam("Demo", team: [
            .init(name: "Lead", role: .lead, provider: .codex),
            .init(name: "Worker", role: .worker, provider: .claude),
            .init(name: "QA", role: .reviewer, provider: .agy)
        ])
        let session = try await RustWindow.connect(["OMNI_NATIVE_PROJECT": base.path, "OMNI_NATIVE_PRESET": "Demo"], home: home)
        let model = session.model
        let watch = Task { await session.core.watch() }
        defer { watch.cancel() }
        await model.createRun(goal: "Lập kế hoạch form thanh toán", presetID: session.preset.id, mode: .rehearsal)
        try #require(model.commandError == nil)
        try await until { model.run?.stage == .plan && model.conversation != nil }
        let thread = try #require(model.conversation)
        #expect(thread.goal == "Lập kế hoạch form thanh toán" && thread.items.isEmpty && thread.canSend)
        let runID = thread.runID

        // A long Vietnamese question within the byte limit, sent once through the window.
        let question = String(repeating: "Tác vụ nào kiểm tra dữ liệu nhập? ", count: 60)
        #expect(question.utf8.count < 8192)
        #expect(await model.sendChat(question))
        // The receipt clears the pending send once the window applies the session's state.
        try await until { model.conversation?.unsent == nil }
        try await until { model.conversation?.items.first?.state == "answered" }
        let first = try #require(model.conversation?.items.first)
        #expect(first.question == question && first.answer?.isEmpty == false)

        // Duplicate acknowledgment: same key and text return the same message; changed text fails.
        let key = ChatThread.newKey(run: runID)
        let receipt = try await client.chat(runID, key: key, text: "Còn rủi ro nào?")
        let again = try await client.chat(runID, key: key, text: "Còn rủi ro nào?")
        #expect(!receipt.replayed && again.replayed && again.messageId == receipt.messageId)
        await #expect(throws: (any Error).self) { try await client.chat(runID, key: key, text: "Khác") }
        // Over the byte limit is refused locally and the window keeps nothing pending.
        #expect(!(await model.sendChat(String(repeating: "ệ", count: 3000))))
        #expect(model.conversation?.unsent == nil)
        model.showsCommandError = false
        try await until { model.conversation?.items.count == 2 && model.conversation?.items.allSatisfy { $0.state == "answered" } == true }

        // Paging: the newest page first, then older rows pinned to the original through_seq.
        let newest = try await client.conversation(runID, limit: 1)
        #expect(newest.items.map(\.messageId) == [receipt.messageId] && newest.hasMore)
        let older = try await client.conversation(runID, before: newest.nextBefore, through: newest.throughSeq, limit: 1)
        #expect(older.items.map(\.messageId) == [first.messageId] && !older.hasMore)

        // Chat text never reaches the filtered timeline or Activity.
        let timeline = try await client.timeline(runID, after: 0)
        let run = try await client.snapshot(runID).run
        #expect(!timeline.items.contains { $0.activity(in: run).text.contains("rủi ro") })
        #expect(!model.store.log.contains { $0.text.contains("rủi ro") || $0.text.contains("Tác vụ nào") })

        // A second run has its own empty thread; switching never carries messages across.
        let second = try await client.start(try CoreIPC.Job(key: "chat-other", project: other, goal: "Run khác", team: [
            .init(name: "Lead", role: .lead, provider: .codex), .init(name: "Worker", role: .worker, provider: .claude),
            .init(name: "QA", role: .reviewer, provider: .agy)
        ], mode: .rehearse, interactive: true))
        let secondThread = try await client.conversation(second.id)
        #expect(secondThread.items.isEmpty && secondThread.goal == "Run khác")
        await session.workspace.open(run: second.id)
        try await until { model.conversation?.runID == second.id }
        #expect(model.conversation?.items.isEmpty == true)
        await session.workspace.open(run: runID)
        try await until { model.conversation?.runID == runID && model.conversation?.items.count == 2 }

        // A lost reply keeps the key and exact text; nothing is resent on its own.
        _ = try? await client.control(.cancel, runID: second.id)
        let before = try await client.conversation(runID)
        #expect(await service.stop())
        #expect(!(await model.sendChat("Hỏi khi mất kết nối")))
        model.showsCommandError = false
        try await until { model.conversation?.unsent?.problem != nil }
        let unsent = try #require(model.conversation?.unsent)
        #expect(unsent.text == "Hỏi khi mất kết nối")
        // Another question cannot start while that outcome is unknown.
        #expect(!(await model.sendChat("Câu khác")))
        model.showsCommandError = false
        #expect(model.conversation?.unsent?.key == unsent.key)

        // Restart offline: the interrupted thread stays readable and refuses the old send.
        service = try serve()
        let revived = try await connect()
        let after = try await revived.conversation(runID)
        #expect(after.items == before.items && !after.canSend && after.goal == before.goal)
        #expect(!after.items.contains { $0.question == "Hỏi khi mất kết nối" })
        #expect(!(await model.sendChat(unsent.text)))
        model.showsCommandError = false
        try await until { model.conversation?.unsent == nil }
        #expect(try await revived.conversation(runID).items.count == 2)
        await #expect(throws: (any Error).self) { try await revived.chat(runID, key: ChatThread.newKey(run: runID), text: "Sau khi dừng") }
    }

    private func until(seconds: Int = 15, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }
}

@MainActor
struct ThreadEntryTests {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    @Test func questionsInterleaveWithChatBySequence() throws {
        let page = try decoder.decode(CoreIPC.Conversation.self, from: Data(#"{"id":4,"parent":null,"goal":"g","lead":"Lead","status":"running","can_send":true,"max_messages":256,"max_text_bytes":8192,"through_seq":40,"has_more":true,"next_before":7,"items":[{"message_id":7,"question":"a","answer":null,"state":"queued","phase":"plan","sent_at":0,"sent_seq":20,"delivered_at":null,"answered_at":null,"updated_seq":20,"context_message_ids":null}]}"#.utf8))
        let history = try decoder.decode(CoreIPC.QuestionHistory.self, from: Data(#"{"id":4,"through_seq":40,"groups":[{"question_id":"q1","version":1,"questions":[],"opened_seq":10,"answered_seq":25,"answers":[],"state":"answered"},{"question_id":"q2","version":2,"questions":[],"opened_seq":30,"answered_seq":null,"answers":null,"state":"open"}]}"#.utf8))
        let thread = ChatThread(page: page)
        // q1 opened before the first loaded chat message, so it waits for older pages; its answer does not.
        #expect(ThreadEntry.merge(thread, questions: history).map(\.id) == ["chat-7", "answered-q1", "asked-q2"])
        let other = try decoder.decode(CoreIPC.QuestionHistory.self, from: Data(#"{"id":5,"through_seq":40,"groups":[]}"#.utf8))
        #expect(ThreadEntry.merge(thread, questions: other).map(\.id) == ["chat-7"])
    }

    @Test func toolRequestsSitWhereCoreOpenedThem() throws {
        let page = try decoder.decode(CoreIPC.Conversation.self, from: Data(#"{"id":4,"parent":null,"goal":"g","lead":"Lead","status":"running","can_send":true,"max_messages":256,"max_text_bytes":8192,"through_seq":40,"has_more":false,"next_before":null,"items":[{"message_id":7,"question":"a","answer":null,"state":"queued","phase":"plan","sent_at":0,"sent_seq":20,"delivered_at":null,"answered_at":null,"updated_seq":20,"context_message_ids":null}]}"#.utf8))
        let tools = try decoder.decode(CoreIPC.ToolsView.self, from: Data(#"{"id":4,"status":"running","enabled":true,"registry":"ok","discovered":null,"adapters":[],"requests":[{"request_id":"t1","version":1,"adapter":"d","operation":"s","state":"denied","decision":"deny"},{"request_id":"t2","version":2,"adapter":"d","operation":"s","state":"pending"}]}"#.utf8))
        let thread = ChatThread(page: page)
        // t1 opened before the message; t2 has no known position and goes last.
        #expect(ThreadEntry.merge(thread, questions: nil, tools: tools, toolSeqs: ["t1": 12]).map(\.id) == ["tool-t1", "chat-7", "tool-t2"])
        let other = try decoder.decode(CoreIPC.ToolsView.self, from: Data(#"{"id":9,"status":"running","enabled":true,"registry":"absent","discovered":null,"adapters":[],"requests":[]}"#.utf8))
        #expect(ThreadEntry.merge(thread, questions: nil, tools: other).map(\.id) == ["chat-7"])
    }

    @Test func structuralRequestsSitWhereCoreRecordedThem() throws {
        let page = try decoder.decode(CoreIPC.Conversation.self, from: Data(#"{"id":4,"parent":null,"goal":"g","lead":"Lead","status":"running","can_send":true,"max_messages":256,"max_text_bytes":8192,"through_seq":40,"has_more":false,"next_before":null,"items":[{"message_id":7,"question":"a","answer":null,"state":"queued","phase":"plan","sent_at":0,"sent_seq":20,"delivered_at":null,"answered_at":null,"updated_seq":20,"context_message_ids":null}]}"#.utf8))
        let views = try ["r1", "r2"].map { id in
            try decoder.decode(CoreIPC.ReplanView.self, from: Data(#"{"id":4,"request_id":"\#(id)","version":1,"state":"rejected"}"#.utf8))
        }
        let elsewhere = try decoder.decode(CoreIPC.ReplanView.self, from: Data(#"{"id":9,"request_id":"r9","version":1,"state":"pending"}"#.utf8))
        let thread = ChatThread(page: page)
        // r1 came before the message; r2 was just sent and has no position yet; another run's request is ignored.
        #expect(ThreadEntry.merge(thread, questions: nil, replans: views + [elsewhere], replanSeqs: ["r1": 12]).map(\.id)
                == ["replan-r1", "chat-7", "replan-r2"])
    }
}

@MainActor
struct ReplanTextTests {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    @Test func summaryAndLayersComeFromCoreFieldsOnly() throws {
        let view = try decoder.decode(CoreIPC.ReplanView.self, from: Data(#"""
        {"id":4,"request_id":"r1","version":1,"state":"pending","reason":"Separate modules","base_graph_version":1,"proposed_graph_version":2,
         "before":[{"id":"a","worker":"Backend","task":"A","writes":["a.js"],"depends_on":[]},{"id":"b","worker":"Frontend","task":"B","writes":["b.js","d.js"],"depends_on":["a"]}],
         "before_edges":[{"from":"a","to":"b"}],"before_executor_overrides":{},"retained":["a"],"requires_new_run":false,
         "tasks":[{"id":"a","worker":"Backend","task":"A","writes":["a.js"],"depends_on":[]},{"id":"b1","worker":"Frontend","task":"B1","writes":["b.js"],"depends_on":["a"]},{"id":"b2","worker":"Frontend","task":"B2","writes":["d.js"],"depends_on":["b1"]}],
         "after_edges":[{"from":"a","to":"b1"},{"from":"b1","to":"b2"}],"executor_overrides":{},"remaining_waves":[["b1"],["b2"]],
         "added":["b1","b2"],"changed":[],"invalidated":["b"],"replaced":{"b":["b1","b2"]}}
        """#.utf8))
        #expect(ReplanCard.summary(view) == "đồ thị v1 → v2 · thay b · thêm b1, b2 · giữ checkpoint a")
        #expect(ReplanCard.title(view, live: true) == "Đang chờ bạn quyết định" && ReplanCard.title(view, live: false) == "Đang chờ")
        // Retained checkpoints first, then Core's remaining waves; before uses dependency depth.
        #expect(ReplanGraph.layers(view.tasks ?? [], remaining: view.remainingWaves, retained: ["a"]).map { $0.map(\.id) } == [["a"], ["b1"], ["b2"]])
        #expect(ReplanGraph.layers(view.before ?? [], remaining: nil, retained: []).map { $0.map(\.id) } == [["a"], ["b"]])
        #expect(AgentCardRow.status("replaced") == "Đã thay")
    }
}

@MainActor
struct AgentCardTextTests {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    @Test func labelsAreHonestAboutRoutesAndTiming() throws {
        let skipped = try decoder.decode(CoreIPC.AgentObservation.self, from: Data(#"{"seq":4,"provider":"agy","model":"","outcome":"quota","skipped":true,"elapsed_ms":0}"#.utf8))
        #expect(AttemptView.observation(skipped) == "agy · model mặc định: bỏ qua, không chạy CLI (hết hạn mức)")
        #expect(AttemptView.route(nil, nil) == nil && AttemptView.route("claude", "") == "claude · model mặc định")
        #expect(AttemptView.duration(80) == "80 ms" && AttemptView.duration(61_000) == "1 phút 1 giây")
        #expect(AgentCardRow.status("needs_fix") == "Cần sửa" && AgentCardRow.status("future_state") == "future_state")
        #expect(AttemptView.reason("auth_required") == "CLI cần đăng nhập")
    }
}
