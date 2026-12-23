import Foundation
import Testing
@testable import OmniCore

/// The hand-over card sends what it shows and starts nothing when Core's team differs from it.
@Suite struct HandoverOrderTests {
    private func agent(_ name: String, _ role: CoreIPC.Role, file: String? = nil) -> CoreIPC.Agent {
        var agent = CoreIPC.Agent(name: name, role: role, provider: .codex, permission: file == nil ? .prompt : .edit)
        agent.scope = file
        return agent
    }

    private var preset: [CoreIPC.Agent] {
        var backend = agent("Backend", .worker, file: "a.js")
        backend.fallbackWorkers = ["Frontend", "Docs"]
        return [agent("Lead", .lead), backend, agent("Frontend", .worker, file: "b.js"),
                agent("Docs", .worker, file: "c.js"), agent("Review", .reviewer)]
    }

    private func order(workers: Set<String> = ["Backend", "Frontend"], test: String = " test.js ",
                       policy: CoreIPC.ExecutionPolicy? = nil) -> CoreIPC.HandoverOrder {
        .init(design: .init(goal: "Sum", approach: "Two modules", acceptance: "Three"), preset: "Web", team: preset,
              workers: workers, test: test, executionPolicy: policy)
    }

    private func assembly(of order: CoreIPC.HandoverOrder, team: [CoreIPC.Agent]? = nil, goal: String? = nil,
                          test: String? = nil, questions: Bool = false,
                          policy: CoreIPC.ExecutionPolicy? = nil) -> CoreIPC.DiscoveryAssembly {
        .init(preset: order.preset, presetDigest: "p", test: test ?? order.test, team: team ?? order.team, reason: "r",
              goal: goal ?? order.design.sharedGoal, digest: "d", workerQuestions: questions, executionPolicy: policy)
    }

    @Test func keepsOnlyTheShownMembersAndTheirBackups() {
        let order = order()
        #expect(order.team.map(\.name) == ["Lead", "Backend", "Frontend", "Review"])
        #expect(order.team[1].fallbackWorkers == ["Frontend"])
        #expect(order.workers == ["Backend", "Frontend"] && order.test == "test.js")
    }

    @Test func acceptsTheSameTeamAndCoresOwnDefaults() {
        let order = order()
        #expect(order.difference(from: assembly(of: order)) == nil)
        // Core fills isolation and version pins itself; they are not the person's choices.
        #expect(order.difference(from: assembly(of: order, policy: .init(workerContext: .task, workspace: .isolated))) == nil)
    }

    @Test func namesWhateverDiffersFromTheCard() {
        let order = order()
        var widened = order.team
        widened[1].editFiles = ["secret.js"]
        #expect(order.difference(from: assembly(of: order, team: widened)) == "đội")
        #expect(order.difference(from: assembly(of: order, goal: "Khác")) == "mục tiêu")
        #expect(order.difference(from: assembly(of: order, test: "other.js")) == "tệp test")
        #expect(order.difference(from: assembly(of: order, questions: true)) == "tùy chọn chạy")
        let scheduled = self.order(policy: .init(maxParallel: 1))
        #expect(scheduled.difference(from: assembly(of: scheduled, policy: .init(maxParallel: 1, workspace: .isolated))) == nil)
        #expect(scheduled.difference(from: assembly(of: scheduled, policy: .init(maxParallel: 3))) == "tùy chọn chạy")
        #expect(order.difference(from: assembly(of: order, policy: .init(maxParallel: 1))) == "tùy chọn chạy")
    }
}
