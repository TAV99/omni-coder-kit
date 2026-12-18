import AppKit
import Foundation
@testable import OmniCore
import SwiftUI
import Testing
@testable import OmniUI

/// Run budget presentation: exact integers at review, Core's counters in usage, narrow widths. Mock-only.
@MainActor
@Suite struct RunBudgetPresentationTests {
    private func support(_ budget: Bool = true) throws -> WorkerSupport {
        let caps = budget ? #","run_budget_capabilities":{"version":1,"min_calls":1,"max_calls":1024,"min_auto_retries":0,"max_auto_retries":1024}"# : ""
        let json = #"{"protocol":1,"pid":1,"running":0,"version":"0.1.0","methods":["v1.execution_report"]\#(caps)}"#
        return WorkerSupport(health: try RPC.decoder().decode(CoreIPC.Health.self, from: Data(json.utf8)))
    }

    private var budgeted: CoreIPC.ExecutionPolicy {
        CoreIPC.ExecutionPolicy(maxParallel: 2, workerContext: .task, runBudget: CoreIPC.RunBudget(maxCalls: 10, maxAutoRetries: 0))
    }

    @Test func summaryShowsBothExactIntegersAndExplicitZero() {
        let rows = Dictionary(uniqueKeysWithValues: ExecutionPolicySummary.rows(budgeted))
        #expect(rows["Tổng lượt gọi mô hình"] == "10")
        #expect(rows["Số lần tự thử lại"] == "0 (không tự thử lại)")
        #expect(rows["Ngân sách toàn run"] == nil)
        var large = budgeted
        large.runBudget = CoreIPC.RunBudget(maxCalls: 1024, maxAutoRetries: 1024)
        let big = Dictionary(uniqueKeysWithValues: ExecutionPolicySummary.rows(large))
        #expect(big["Tổng lượt gọi mô hình"] == "1024" && big["Số lần tự thử lại"] == "1024")
        let off = Dictionary(uniqueKeysWithValues: ExecutionPolicySummary.rows(CoreIPC.ExecutionPolicy()))
        #expect(off["Ngân sách toàn run"] == "tắt" && off["Tổng lượt gọi mô hình"] == nil)
    }

    @Test func usageShowsCoreCountersBesideTheLimits() throws {
        let zero = #"{"calls":9,"errors":0,"blocked":1,"input_bytes":0,"serialized_bytes":0,"output_bytes":0,"estimated_input_tokens":0,"estimated_output_tokens":0,"removed_context_bytes":0}"#
        func report(_ budget: String) throws -> CoreIPC.ExecutionReport {
            let json = #"{"id":4,"enabled":true,"execution_policy":{"run_budget":{"max_calls":9,"max_auto_retries":0}},"estimator":"utf8_bytes_div4","totals":\#(zero),"by_role":{},"by_provider":{},"reused_tasks":0,"attempts":[]\#(budget)}"#
            return try RPC.decoder().decode(CoreIPC.ExecutionReport.self, from: Data(json.utf8))
        }
        let limits = CoreIPC.RunBudget(maxCalls: 9, maxAutoRetries: 0)
        let used = try report(#","run_budget":{"calls_reserved":9,"auto_retries_reserved":0,"remaining_calls":0,"remaining_auto_retries":0}"#)
        let rows = Dictionary(uniqueKeysWithValues: ExecutionUsageSection.budgetRows(used, limits: limits))
        #expect(rows["Tổng lượt gọi mô hình"] == "đã giữ 9 / 9 · còn 0")
        #expect(rows["Số lần tự thử lại"] == "đã dùng 0 / 0 · còn 0")
        let unknown = Dictionary(uniqueKeysWithValues: ExecutionUsageSection.budgetRows(try report(""), limits: limits))
        #expect(unknown["Tổng lượt gọi mô hình"] == "giới hạn 9 · chưa biết")
        let bad = Dictionary(uniqueKeysWithValues: ExecutionUsageSection.budgetRows(try report(#","run_budget":{"calls_reserved":"x"}"#), limits: limits))
        #expect(bad["Số lần tự thử lại"]?.contains("không đọc được") == true)
        #expect(ExecutionUsageSection.symbol("run_call_limit") == "number.circle")
    }

    @Test func retryNoteKeepsTheSameLimitsAndFreshCounters() {
        let note = RunRetryInspector.budgetRetryNote(CoreIPC.RunBudget(maxCalls: 6, maxAutoRetries: 0))
        #expect(note.contains("6 lượt gọi") && note.contains("0 (không tự thử lại)") && note.contains("bộ đếm mới") && note.contains("tạo run mới"))
    }

    /// New Run and Team Review share this editor; it must fit the narrow detail column with the budget on,
    /// on a connection with and without budget support.
    @Test func editorFitsTheNarrowDetailColumn() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        for supported in [true, false] {
            let support = try support(supported)
            let host = NSHostingController(rootView: Form {
                ExecutionPolicySection(policy: .constant(budgeted), mode: .coordinate, providers: [.claude, .agy], support: support)
            }.formStyle(.grouped))
            let width = host.sizeThatFits(in: CGSize(width: 1, height: 3000)).width
            #expect(width <= DiscoveryLayoutTests.narrowDetail, "budget editor needs \(width) pt")
        }
        let summary = NSHostingController(rootView: ExecutionPolicySummary(policy: budgeted))
        #expect(summary.sizeThatFits(in: CGSize(width: 1, height: 2000)).width <= DiscoveryLayoutTests.narrowDetail)
    }
}
