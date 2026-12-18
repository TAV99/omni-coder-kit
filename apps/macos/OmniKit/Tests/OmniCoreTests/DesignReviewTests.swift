import Foundation
import Testing
@testable import OmniCore

/// Offline unit tests for Lead P3 design review, team assembly wire encoding and capability gating.
struct DesignReviewTests {
    private func health(methods: [String]?) throws -> CoreIPC.Health {
        let list = methods.map { "[\($0.map { "\"\($0)\"" }.joined(separator: ","))]" } ?? "null"
        return try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":1,"running":0,"version":"0.1.0","methods":\#(list)}"#.utf8
        ))
    }

    @Test func capabilityGatingRequiresAllP3Methods() throws {
        let p2Only = try health(methods: [
            "v1.discovery_open", "v1.discovery_list", "v1.discovery_read",
            "v1.discovery_send", "v1.discovery_cancel",
        ])
        #expect(!RustCoreClient.supportsDesignReview(p2Only))
        #expect(!RustCoreClient.supportsTeamAssembly(p2Only))

        let reviewOnly = try health(methods: [
            "v1.design_propose", "v1.design_edit", "v1.design_decide",
        ])
        #expect(RustCoreClient.supportsDesignReview(reviewOnly))
        #expect(!RustCoreClient.supportsTeamAssembly(reviewOnly))

        let full = try health(methods: [
            "v1.design_propose", "v1.design_edit", "v1.design_decide",
            "v1.team_propose", "v1.design_start_plan",
        ])
        #expect(RustCoreClient.supportsDesignReview(full))
        #expect(RustCoreClient.supportsTeamAssembly(full))
    }

    @Test func sharedGoalFormatAndUtf8ByteLimit() {
        let base = CoreIPC.DesignProposal(goal: "Sum", approach: "Two modules", acceptance: "Sum is three")
        #expect(base.sharedGoal == "Sum\n\nThiết kế\nTwo modules\n\nTiêu chí nghiệm thu\nSum is three")
        #expect(base.fitsByteLimit && base.isNonBlank)

        let prefixBytes = "\n\nThiết kế\n\n\nTiêu chí nghiệm thu\n".utf8.count
        let budget = CoreIPC.maxDiscoveryTextBytes - prefixBytes - 2 // 1 byte goal + 1 byte acceptance
        let exact = CoreIPC.DesignProposal(
            goal: "g",
            approach: String(repeating: "a", count: budget),
            acceptance: "c"
        )
        #expect(exact.sharedGoalBytes == CoreIPC.maxDiscoveryTextBytes && exact.fitsByteLimit)

        let over = CoreIPC.DesignProposal(
            goal: "g",
            approach: String(repeating: "a", count: budget + 1),
            acceptance: "c"
        )
        #expect(over.sharedGoalBytes == CoreIPC.maxDiscoveryTextBytes + 1 && !over.fitsByteLimit)
        #expect(!CoreIPC.DesignProposal(goal: " ", approach: "a", acceptance: "c").isNonBlank)
        #expect(!CoreIPC.DesignProposal(goal: "g", approach: "a\0b", acceptance: "c").isNonBlank)
    }

    private func snakeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }

    @Test func teamProposeWireEncodingMatchesP3ContractAndOmitsUnusedFields() throws {
        // Explicit selection with opted-in worktree execution policy matching P3-design-team.md.
        let policy = CoreIPC.ExecutionPolicy(
            maxParallel: 2,
            workerContext: .task,
            workspace: .gitWorktree
        )
        let explicit = RustCoreClient.TeamProposeParams(
            thread: 4, version: 3, key: "select-1", preset: "Pool", test: "test.js",
            workers: ["Backend", "Frontend"], workerQuestions: nil, executionPolicy: policy.submitted
        )
        let data = try snakeEncoder().encode(explicit)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["thread"] as? Int == 4)
        #expect(object["version"] as? Int == 3)
        #expect(object["key"] as? String == "select-1")
        #expect(object["preset"] as? String == "Pool")
        #expect(object["test"] as? String == "test.js")
        #expect(object["workers"] as? [String] == ["Backend", "Frontend"])
        #expect(object["worker_questions"] == nil)
        let encodedPolicy = try #require(object["execution_policy"] as? [String: Any])
        #expect(encodedPolicy["max_parallel"] as? Int == 2)
        #expect(encodedPolicy["worker_context"] as? String == "task")
        #expect(encodedPolicy["workspace"] as? String == "git_worktree")
        #expect(encodedPolicy["order"] == nil && encodedPolicy["max_worker_bytes"] == nil)

        // Lead recommendation omits `workers`, `worker_questions`, and `execution_policy`.
        let recommend = RustCoreClient.TeamProposeParams(
            thread: 4, version: 3, key: "rec-1", preset: "Pool", test: "test.js",
            workers: nil, workerQuestions: nil, executionPolicy: nil
        )
        let recData = try snakeEncoder().encode(recommend)
        let recObj = try #require(try JSONSerialization.jsonObject(with: recData) as? [String: Any])
        #expect(recObj["workers"] == nil)
        #expect(recObj["worker_questions"] == nil)
        #expect(recObj["execution_policy"] == nil)
    }

    @Test func teamProposeEnforcesPolicyAndWorktreeCapabilityGates() async throws {
        let baseHealth = try health(methods: ["v1.team_propose"])
        let client = RustCoreClient(health: baseHealth, home: URL(filePath: "/private/tmp/unused"))
        await #expect(throws: IPCError.unsupported("v1.execution_report")) {
            _ = try await client.teamPropose(
                thread: 1, version: 2, key: "k1", preset: "Pool", test: "test.js",
                workers: ["Backend"], executionPolicy: CoreIPC.ExecutionPolicy(maxParallel: 2)
            )
        }

        let noWorktree = try health(methods: ["v1.team_propose", "v1.execution_report"])
        let noWorktreeClient = RustCoreClient(health: noWorktree, home: URL(filePath: "/private/tmp/unused"))
        await #expect(throws: IPCError.unsupported("v1.task_workspaces")) {
            _ = try await noWorktreeClient.teamPropose(
                thread: 1, version: 2, key: "k2", preset: "Pool", test: "test.js",
                workers: ["Backend"], executionPolicy: CoreIPC.ExecutionPolicy(workspace: .gitWorktree)
            )
        }

        let noDialogue = try health(methods: ["v1.team_propose", "v1.execution_report", "v1.task_workspaces", "v1.task_diff"])
        let noDialogueClient = RustCoreClient(health: noDialogue, home: URL(filePath: "/private/tmp/unused"))
        await #expect(throws: IPCError.unsupported("v1.worker_dialogue")) {
            _ = try await noDialogueClient.teamPropose(
                thread: 1, version: 2, key: "k3", preset: "Pool", test: "test.js",
                workers: ["Backend"], workerQuestions: true
            )
        }
    }

    @Test func fallbackCoverageReportsRetainedAndRemovedFallbacks() {
        var presetFrontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        presetFrontend.fallbackWorkers = ["Backend", "Helper"]
        var resolvedFrontend = presetFrontend
        resolvedFrontend.fallbackWorkers = ["Backend"]

        let diff = DesignReviewText.fallbackSummary(for: resolvedFrontend, in: [presetFrontend])
        #expect(diff.retained == ["Backend"])
        #expect(diff.removed == ["Helper"])
    }
}
