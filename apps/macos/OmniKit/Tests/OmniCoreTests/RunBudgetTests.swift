import Foundation
import Testing
@testable import OmniCore

/// Run budget wire contract (native/LEAD-EXECUTION.md#run-budget), offline and mock-only.
/// The real-Core cases are in `RustRunBudgetTests`.
@Suite struct RunBudgetTests {
    private let decoder = RPC.decoder()
    static let capabilities = #"{"version":1,"min_calls":1,"max_calls":1024,"min_auto_retries":0,"max_auto_retries":1024}"#

    private func json(_ value: some Encodable) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONSerialization.jsonObject(with: encoder.encode(value)) as! [String: Any]
    }

    private func policy(_ budget: String) throws -> CoreIPC.ExecutionPolicy {
        try decoder.decode(CoreIPC.ExecutionPolicy.self, from: Data(#"{"max_parallel":2,"run_budget":\#(budget)}"#.utf8))
    }

    static func health(_ budget: String?, pid: Int = 7, methods: String = #""v1.execution_report""#) throws -> CoreIPC.Health {
        let extra = budget.map { #","run_budget_capabilities":"# + $0 } ?? ""
        let json = #"{"protocol":1,"pid":\#(pid),"running":0,"version":"0.1.0","methods":[\#(methods)]\#(extra)}"#
        return try RPC.decoder().decode(CoreIPC.Health.self, from: Data(json.utf8))
    }

    static func support(_ budget: String? = capabilities) throws -> WorkerSupport {
        WorkerSupport(health: try health(budget))
    }

    // MARK: Policy field

    @Test func omittedAndZeroAreDifferentAndRoundTripExactly() throws {
        let none = try decoder.decode(CoreIPC.ExecutionPolicy.self, from: Data(#"{"max_parallel":2}"#.utf8))
        #expect(none.runBudget == nil && none.isRepresentable)
        #expect(try json(none.submitted)["run_budget"] == nil)
        let zero = try policy(#"{"max_calls":10,"max_auto_retries":0}"#)
        #expect(zero.runBudget == CoreIPC.RunBudget(maxCalls: 10, maxAutoRetries: 0))
        #expect(zero.isValid && zero.isRepresentable)
        let wire = try #require(try json(zero.submitted)["run_budget"] as? [String: Any])
        #expect(wire.count == 2 && wire["max_calls"] as? Int == 10 && wire["max_auto_retries"] as? Int == 0)
        // The normalized form keeps the budget, so a gate without it never matches the review.
        #expect(zero.normalized.runBudget == zero.runBudget)
        #expect(!zero.matchesReview(none) && !none.matchesReview(zero))
        var raised = zero
        raised.runBudget?.maxCalls = 11
        #expect(!zero.matchesReview(raised))
        let again = try decoder.decode(CoreIPC.ExecutionPolicy.self, from: JSONSerialization.data(withJSONObject: json(zero.submitted)))
        #expect(again == zero.submitted)
    }

    @Test func boundariesFollowCoreV1() throws {
        for (calls, retries, valid) in [(1, 0, true), (1024, 1024, true), (0, 0, false), (1025, 0, false), (1, -1, false), (1, 1025, false)] {
            let p = try policy(#"{"max_calls":\#(calls),"max_auto_retries":\#(retries)}"#)
            #expect(p.isRepresentable)
            #expect(p.isValid == valid, "calls \(calls) retries \(retries)")
            #expect(try Self.support().issues(p).isEmpty == valid)
        }
        // An invalid budget never reaches the wire.
        var draft = RunDraft(goal: "Fix", preset: "T", team: RunDraftTests.base, mode: .coordinate, test: "test.js")
        draft.executionPolicy = try policy(#"{"max_calls":0,"max_auto_retries":0}"#)
        #expect(draft.problems.contains { $0.contains("Ngân sách toàn run") })
        #expect(throws: IPCError.self) { try draft.job(key: "k", project: FileManager.default.temporaryDirectory) }
    }

    /// Null, missing fields, fractions, overflow and unknown fields keep the run readable but are never resent.
    @Test func malformedStoredBudgetsStayVisibleAndBlockWrites() throws {
        for raw in [#"null"#, #"{"max_calls":1}"#, #"{"max_calls":1.5,"max_auto_retries":0}"#,
                    #"{"max_calls":99999999999999999999,"max_auto_retries":0}"#, #"{"max_calls":"2","max_auto_retries":0}"#] {
            let p = try policy(raw)
            #expect(p.runBudget == nil, "\(raw)")
            #expect(!p.isRepresentable && !p.isValid, "\(raw)")
            #expect(p.unrepresentable.contains { $0.contains("run_budget") }, "\(raw)")
            #expect(try Self.support().issues(p).first?.contains("không hiểu") == true)
            #expect(throws: IPCError.self) { try RustSession.requireReviewable(p) }
        }
        let extra = try policy(#"{"max_calls":2,"max_auto_retries":1,"extra":0}"#)
        #expect(extra.runBudget?.maxCalls == 2 && !extra.isRepresentable && extra.unrepresentable == ["run_budget.extra"])
        #expect(try Self.support().issues(extra).first?.contains("run_budget.extra") == true)
        // The visible text keeps the original values.
        #expect(try policy(#"{"max_calls":1}"#).unrecognized == ["run_budget={maxCalls=1}"])
        #expect(try policy("null").unrecognized == ["run_budget=null"])
    }

    // MARK: Capabilities per connection

    @Test func capabilitiesAreNegotiatedPerConnection() throws {
        let current = try Self.support()
        #expect(current.runBudget && current.budgetCallsRange == 1...1024 && current.budgetRetriesRange == 0...1024)
        let legacy = try Self.support(nil)
        #expect(!legacy.runBudget && legacy.runBudgetNote == RunBudgetText.unsupported && !legacy.runBudgetRejected)
        // A reconnect builds support from the new health only.
        #expect(WorkerSupport(health: try Self.health(nil, pid: 8)) != current)
        for bad in [#"{"version":2,"min_calls":1,"max_calls":1024,"min_auto_retries":0,"max_auto_retries":1024}"#,
                    #"{"version":"1"}"#, #"[]"#,
                    #"{"version":1,"min_calls":10,"max_calls":5,"min_auto_retries":0,"max_auto_retries":1}"#,
                    #"{"version":1,"min_calls":1,"max_calls":8}"#] {
            let s = try Self.support(bad)
            #expect(!s.runBudget, "\(bad)")
        }
        #expect(try Self.support(#"{"version":"1"}"#).runBudgetRejected)
        #expect(try Self.support("null").runBudgetCapabilities == nil)
        // Health without the usage report cannot take a budget.
        #expect(!WorkerSupport(health: try Self.health(Self.capabilities, methods: #""v1.graph""#)).runBudget)
        // Unknown fields in a v1 object are ignored; narrower bounds intersect with Core v1.
        let narrow = try Self.support(#"{"version":1,"min_calls":5,"max_calls":2000,"min_auto_retries":1,"max_auto_retries":3,"future":true}"#)
        #expect(narrow.budgetCallsRange == 5...1024 && narrow.budgetRetriesRange == 1...3)
        let p = try policy(#"{"max_calls":4,"max_auto_retries":0}"#)
        let issues = narrow.issues(p)
        #expect(issues.count == 2 && issues[0].contains("5 đến 1024; đang là 4") && issues[1].contains("1 đến 3; đang là 0"))
    }

    @Test func unsupportedConnectionsKeepTheLimitsAndRefuseEveryWrite() throws {
        let p = try policy(#"{"max_calls":10,"max_auto_retries":0}"#)
        for support in [try Self.support(nil), try Self.support(#"{"version":9}"#),
                        WorkerSupport(executionPolicy: true, taskWorktrees: true)] {
            let issues = support.issues(p)
            #expect(issues.count == 1 && issues[0].contains("10 lượt gọi, 0 lần tự thử lại"))
            #expect(throws: IPCError.self) {
                try RustSession.requireApprovable(gate: p.normalized, run: p.normalized, support: support)
            }
        }
        // A legacy run without a budget stays usable on the same connection.
        let legacy = try decoder.decode(CoreIPC.ExecutionPolicy.self, from: Data(#"{"max_parallel":2}"#.utf8))
        #expect(try Self.support(nil).issues(legacy).isEmpty)
        try RustSession.requireApprovable(gate: legacy.normalized, run: legacy.normalized, support: try Self.support(nil))
    }

    @Test func approvalNeedsTheRunsOwnPolicy() throws {
        let p = try policy(#"{"max_calls":10,"max_auto_retries":0}"#).normalized
        try RustSession.requireApprovable(gate: p, run: p, support: try Self.support())
        var other = p
        other.runBudget?.maxAutoRetries = 1
        #expect(throws: IPCError.self) { try RustSession.requireApprovable(gate: other, run: p, support: try Self.support()) }
        #expect(throws: IPCError.self) { try RustSession.requireApprovable(gate: nil, run: p, support: try Self.support()) }
    }

    @Test func approvalRejectsMissingOrUnreadableRunAndNarrowerConnection() throws {
        let p = try policy(#"{"max_calls":10,"max_auto_retries":0}"#).normalized
        let unreadable = try policy(#"{"max_calls":10}"#)
        let full = try Self.support()
        let narrow = try Self.support(#"{"version":1,"min_calls":1,"max_calls":9,"min_auto_retries":0,"max_auto_retries":1}"#)
        #expect(throws: IPCError.self) { try RustSession.requireApprovable(gate: p, run: nil, support: full) }
        #expect(throws: IPCError.self) { try RustSession.requireApprovable(gate: p, run: unreadable, support: full) }
        #expect(throws: IPCError.self) { try RustSession.requireApprovable(gate: p, run: p, support: narrow) }
    }

    // MARK: Retry, prefill and key replay

    private func stoppedRun(_ budget: String, code: String) throws -> CoreIPC.Run {
        let project = FileManager.default.temporaryDirectory.path
        let json = #"{"id":7,"key":"k","project":"\#(project)","goal":"Goal","status":"failed","phase":"cook","started":1800000000,"test":"test.js","team":\#(DesktopProjectionTests.team),"rehearsal":false,"coordinated":true,"interactive":true,"error_code":"\#(code)","execution_policy":{"order":"critical_path","max_parallel":2,"provider_limits":{},"worker_context":"full","run_budget":\#(budget)}}"#
        return try decoder.decode(CoreIPC.Run.self, from: Data(json.utf8))
    }

    @Test func retryResendsTheReviewedLimitsAndNeverRaisesThem() throws {
        let run = try stoppedRun(#"{"max_calls":6,"max_auto_retries":0}"#, code: "auto_retry_limit")
        let job = try RustSession.retryJob(for: run, key: "child", shareHandoff: false, questions: true, support: try Self.support())
        #expect(job.parent == 7 && job.key == "child")
        #expect(job.executionPolicy?.runBudget == CoreIPC.RunBudget(maxCalls: 6, maxAutoRetries: 0))
        let wire = try #require(try json(job)["execution_policy"] as? [String: Any])
        #expect((wire["run_budget"] as? [String: Int]) == ["max_calls": 6, "max_auto_retries": 0])
        #expect(throws: IPCError.self) {
            try RustSession.retryJob(for: run, key: "child", shareHandoff: false, questions: true, support: try Self.support(nil))
        }
        // A malformed stored budget is never resent, whatever the connection.
        let bad = try stoppedRun(#"{"max_calls":6}"#, code: "run_call_limit")
        #expect(throws: IPCError.self) {
            try RustSession.retryJob(for: bad, key: "child", shareHandoff: false, questions: true, support: try Self.support())
        }
    }

    @Test func budgetCodesAreLocalLimitsWithTheirOwnWording() {
        let calls = ExecutionText.failure("run_call_limit") ?? ""
        let retries = ExecutionText.failure("auto_retry_limit") ?? ""
        #expect(calls != retries && !calls.isEmpty && !retries.isEmpty)
        for text in [calls, retries] {
            #expect(text.contains("không phải hạn mức tài khoản") && text.contains("đăng nhập") && text.contains("run mới"))
        }
        #expect(calls.contains("công cụ worker"))
        #expect(ExecutionText.reason("run_call_limit") == "Hết lượt gọi của run")
        #expect(ExecutionText.reason("auto_retry_limit") == "Hết lượt tự thử lại")
        #expect(WorkerText.policyRefusals.isSuperset(of: ["run_call_limit", "auto_retry_limit"]))
        #expect(WorkerText.limitRefusals.isSuperset(of: ["run_call_limit", "auto_retry_limit"]))
        // The worker tool limit stays a separate, per-dispatch message.
        #expect(ExecutionText.failure("worker_tool_limit") != calls)
    }

    // MARK: Usage report

    private func report(_ budget: String?, policy: String = #"{"max_calls":10,"max_auto_retries":0}"#) throws -> CoreIPC.ExecutionReport {
        let field = budget.map { #","run_budget":\#($0)"# } ?? ""
        let zero = #"{"calls":0,"errors":0,"blocked":0,"input_bytes":0,"serialized_bytes":0,"output_bytes":0,"estimated_input_tokens":0,"estimated_output_tokens":0,"removed_context_bytes":0}"#
        let json = #"{"id":4,"enabled":true,"execution_policy":{"max_parallel":2,"run_budget":\#(policy)},"estimator":"utf8_bytes_div4","totals":\#(zero),"by_role":{},"by_provider":{},"reused_tasks":0,"attempts":[]\#(field)}"#
        return try decoder.decode(CoreIPC.ExecutionReport.self, from: Data(json.utf8))
    }

    @Test func reportRejectsOverflowWithoutLosingOtherUsage() throws {
        for counters in [
            #"{"calls_reserved":9223372036854775807,"remaining_calls":1,"auto_retries_reserved":0,"remaining_auto_retries":0}"#,
            #"{"calls_reserved":10,"remaining_calls":0,"auto_retries_reserved":1,"remaining_auto_retries":9223372036854775807}"#
        ] {
            let r = try report(counters)
            #expect(r.runBudgetMalformed && r.runBudget == nil && r.totals.calls == 0)
        }
    }

    @Test func reportCountersAreReadNeverInferred() throws {
        let used = try report(#"{"calls_reserved":10,"auto_retries_reserved":0,"remaining_calls":0,"remaining_auto_retries":0}"#)
        #expect(used.runBudget == CoreIPC.RunBudgetUsage(callsReserved: 10, remainingCalls: 0, autoRetriesReserved: 0, remainingAutoRetries: 0))
        #expect(!used.runBudgetMalformed && used.totals.calls == 0)
        let missing = try report(nil)
        #expect(missing.runBudget == nil && !missing.runBudgetMalformed)
        for bad in [#"null"#, #"{"calls_reserved":1}"#, #"{"calls_reserved":-1,"auto_retries_reserved":0,"remaining_calls":11,"remaining_auto_retries":0}"#,
                    #"{"calls_reserved":3,"auto_retries_reserved":0,"remaining_calls":3,"remaining_auto_retries":0}"#] {
            let r = try report(bad)
            #expect(r.runBudget == nil && r.runBudgetMalformed, "\(bad)")
        }
    }
}
