import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// P8 against a disposable Core. Rehearsal asks a fixed methods/deadline group and prompts no model.
@MainActor
struct RustQuestionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func clarificationAnswersOnceAndSurvivesRestart() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let base = URL(filePath: "/private/tmp").appendingPathComponent("questions-" + UUID().uuidString)
        let home = base.appendingPathComponent("core")
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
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
        let team: [CoreIPC.Agent] = [
            .init(name: "Lead", role: .lead, provider: .codex),
            .init(name: "Worker", role: .worker, provider: .claude),
            .init(name: "QA", role: .reviewer, provider: .agy)
        ]
        try await client.saveTeam("Demo", team: team)
        let session = try await RustWindow.connect(["OMNI_NATIVE_PROJECT": base.path, "OMNI_NATIVE_PRESET": "Demo"], home: home)
        let model = session.model
        #expect(session.workspace.session.supportsQuestions)
        let watch = Task { await session.core.watch() }
        defer { watch.cancel() }
        #expect(await session.workspace.createRun(RunDraft(goal: "Lập kế hoạch đăng nhập cho ứng dụng", preset: "Demo",
                                                           team: team, mode: .rehearse, askQuestions: true)))
        try await until { model.desktop?.gate?.isClarification == true && model.desktop?.questions?.groups.count == 1 }
        let group = try #require(model.desktop?.questions?.groups.first)
        let runID = try #require(model.desktop?.questions?.id)
        #expect(group.state == "open" && model.desktop?.gate?.opens(group) == true)
        #expect(try await client.snapshot(runID).run.interactiveQuestions == true)

        // Ordinary chat stays advisory while the gate waits.
        #expect(await model.sendChat("Câu hỏi này có bắt buộc không?"))
        try await until { model.conversation?.items.first?.state == "answered" }
        #expect(model.desktop?.gate?.isClarification == true)

        // Pause refuses a new answer locally and in Core; the draft is kept.
        let draftKey = AppModel.draftKey(run: runID, group: group)
        var draft = QuestionDraft()
        draft.selected["methods"] = ["apple", "email"]
        draft.text["deadline"] = "Thứ Sáu, trước buổi demo với khách hàng"
        model.questionDrafts[draftKey] = draft
        let answers = draft.answers(for: group.questions)
        #expect(answers.first?.selected == ["email", "apple"])
        _ = try await client.control(.pause, runID: runID)
        try await until { model.desktop?.status == "paused" }
        #expect(!(await model.answerQuestions(group, answers: answers)))
        model.showsCommandError = false
        await #expect(throws: (any Error).self) {
            try await client.answerQuestions(runID, questionId: "q1", version: 1, key: "paused-key", answers: answers)
        }
        #expect(model.questionDrafts[draftKey] == draft && model.desktop?.pendingAnswer == nil)
        _ = try await client.control(.resume, runID: runID)
        try await until { model.desktop?.status == "running" }

        // A second window on the same run sees the same gate; only one answer can be saved.
        let other = try await RustWindow.connect(["OMNI_NATIVE_RUN_ID": String(runID)], home: home)
        let otherWatch = Task { await other.core.watch() }
        defer { otherWatch.cancel() }
        try await until { other.model.desktop?.gate?.isClarification == true && other.model.desktop?.questions != nil }
        #expect(await model.answerQuestions(group, answers: answers))
        #expect(model.questionDrafts[draftKey] == nil)
        #expect(!(await other.model.answerQuestions(group, answers: [.init(id: "methods", selected: ["email"])])))
        try await until { other.model.desktop?.questions?.groups.first?.state == "answered" }
        #expect(other.model.desktop?.pendingAnswer == nil && other.model.desktop?.gate?.opens(group) != true)

        // Saved in declared order; the plan gate keeps its own version and is not approved.
        try await until { model.desktop?.gate?.kind == "plan" }
        let saved = try #require(model.desktop?.questions?.groups.first)
        #expect(saved.state == "answered" && saved.answers == answers)
        #expect(model.desktop?.status == "running" && model.run?.stage == .plan)
        // Question text stays out of Activity; the timeline names only the group.
        #expect(!model.store.log.contains { $0.text.contains("Thứ Sáu") || $0.text.contains("Sign-in") })

        let pinned = try await client.questions(runID, through: saved.openedSeq)
        #expect(pinned.groups.first?.state == "open" && pinned.throughSeq == saved.openedSeq)

        // Cancel: the history stays readable and no form reopens.
        _ = try await client.control(.cancel, runID: runID)
        try await until { model.desktop?.status == "cancelled" && model.desktop?.gate == nil }
        #expect(model.desktop?.questions?.groups.first?.answers == answers)

        // A recovered child starts its own thread and its own question history.
        await session.workspace.retryRun(shareHandoff: false)
        try await until {
            model.conversation?.parent == runID && model.desktop?.questions?.id == model.conversation?.runID
                && model.desktop?.gate?.isClarification == true
        }
        let child = try #require(model.conversation?.runID)
        #expect(child != runID && model.conversation?.items.isEmpty == true)
        // Child selection resets the card cursor: no parent card survives, and a question has no cards yet.
        #expect(model.desktop?.agents.map { $0.runID == child && $0.cards.isEmpty } ?? true)
        #expect(model.desktop?.questions?.groups.map(\.state) == ["open"])

        // Duplicate acknowledgment: the same key and normalized answers replay; anything else fails.
        let reversed: [CoreIPC.QuestionAnswer] = [.init(id: "methods", selected: ["apple", "email"])]
        let receipt = try await client.answerQuestions(child, questionId: "q1", version: 1, key: "answer-dup", answers: reversed)
        let again = try await client.answerQuestions(child, questionId: "q1", version: 1, key: "answer-dup", answers: reversed)
        #expect(!receipt.replayed && again.replayed)
        await #expect(throws: (any Error).self) {
            try await client.answerQuestions(child, questionId: "q1", version: 1, key: "answer-dup",
                                             answers: [.init(id: "methods", selected: ["email"])])
        }
        await #expect(throws: (any Error).self) {
            try await client.answerQuestions(child, questionId: "q1", version: 1, key: "answer-other", answers: reversed)
        }
        try await until { model.desktop?.questions?.groups.first?.answers?.first?.selected == ["email", "apple"] }
        _ = try await client.control(.cancel, runID: child)
        try await until { model.desktop?.status == "cancelled" }

        // Restart offline: both histories survive and the receipt still replays.
        let parentHistory = try await client.questions(runID)
        let childHistory = try await client.questions(child)
        #expect(await service.stop())
        service = try serve()
        let revived = try await connect()
        #expect(try await revived.questions(runID) == parentHistory)
        #expect(try await revived.questions(child) == childHistory)
        #expect(try await revived.answerQuestions(child, questionId: "q1", version: 1, key: "answer-dup", answers: reversed).replayed)
        await session.workspace.open(run: runID)
        try await until { model.desktop?.questions?.id == runID && model.desktop?.questions?.groups.first?.answers == answers }
        #expect(model.desktop?.gate == nil)

        // A lost receipt keeps one key and payload; after a restart the old form never reopens.
        await session.workspace.open(run: child)
        await session.workspace.retryRun(shareHandoff: false)
        try await until { model.conversation?.parent == child && model.desktop?.gate?.isClarification == true }
        let last = try #require(model.desktop?.questions?.groups.first)
        #expect(await service.stop())
        #expect(!(await model.answerQuestions(last, answers: reversed)))
        model.showsCommandError = false
        try await until { model.desktop?.pendingAnswer?.problem != nil }
        let lost = try #require(model.desktop?.pendingAnswer)
        #expect(lost.problem != nil && lost.answers == [.init(id: "methods", selected: ["email", "apple"])])
        #expect(!(await model.answerQuestions(last, answers: [.init(id: "methods", selected: ["email"])])))
        model.showsCommandError = false
        #expect(model.desktop?.pendingAnswer?.key == lost.key)
        service = try serve()
        _ = try await connect()
        #expect(!(await model.answerQuestions(last, answers: reversed)))
        model.showsCommandError = false
        try await until { model.desktop?.pendingAnswer == nil && model.desktop?.questions?.groups.first?.state == "interrupted" }
        #expect(model.desktop?.gate?.opens(last) != true)
    }

    private func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }
}
