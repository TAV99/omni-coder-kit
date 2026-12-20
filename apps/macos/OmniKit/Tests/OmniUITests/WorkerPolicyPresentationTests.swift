import AppKit
import Foundation
@testable import OmniCore
import SwiftUI
import Testing
@testable import OmniUI

/// I3 presentation: what the person reviews before approval, and the editor in narrow windows.
@MainActor
@Suite struct WorkerPolicyPresentationTests {
    private func support(_ capabilities: Bool = true) throws -> WorkerSupport {
        let caps = capabilities ? #","worker_capabilities":{"version":1,"features":["isolated_workspace","worker_tools","context_compaction","worker_artifacts","isolated_default"],"providers":["codex","claude","agy"],"limits":{"min_calls":2,"max_calls":8,"min_timeout_seconds":1,"max_timeout_seconds":180,"max_version_bytes":64,"min_worker_bytes":1024,"max_worker_bytes":262144,"default_editor_bytes":32768,"artifact_file_bytes":4194304,"artifact_total_bytes":16777216,"max_event_bytes":65536,"max_review_bytes":196608,"max_reply_bytes":4194304}}"# : ""
        let json = #"{"protocol":1,"pid":1,"running":0,"version":"0.1.0","methods":["v1.execution_report","v1.task_workspaces","v1.task_diff","v1.probe"]\#(caps)}"#
        return WorkerSupport(health: try RPC.decoder().decode(CoreIPC.Health.self, from: Data(json.utf8)))
    }

    private var artifacts: CoreIPC.ExecutionPolicy {
        CoreIPC.ExecutionPolicy(maxParallel: 2, workerContext: .task, maxWorkerBytes: 65_536, workspace: .isolated,
                                workerTools: CoreIPC.WorkerTools(versions: ["codex": "offline 1.0", "agy": "phiên bản 2 (beta)"],
                                                                 maxCalls: 4, timeoutSeconds: 10),
                                workerArtifacts: true)
    }

    @Test func summaryShowsEveryReviewedChoiceVerbatim() {
        let rows = Dictionary(uniqueKeysWithValues: ExecutionPolicySummary.rows(artifacts))
        #expect(rows["Nơi làm việc"] == "Không gian cô lập")
        #expect(rows["Ngữ cảnh worker"] == "Chỉ tệp của tác vụ")
        #expect(rows["Phiên bản CLI"] == "Antigravity CLI “phiên bản 2 (beta)”, Codex CLI “offline 1.0”")
        #expect(rows["Số lần gọi mỗi lượt"] == "4")
        #expect(rows["Thời gian mỗi lần gọi"] == "10 giây")
        #expect(rows["Artifact riêng"] == "bật · lưu trong Core")
        #expect(rows["Không hiểu"] == nil)
        let legacy = Dictionary(uniqueKeysWithValues: ExecutionPolicySummary.rows(CoreIPC.ExecutionPolicy()))
        #expect(legacy["Công cụ worker"] == "tắt" && legacy["Nơi làm việc"] == "Ảnh chụp chung")
    }

    @Test func choicesNeverRewriteALoadedPolicy() throws {
        let old = WorkerSupport(executionPolicy: true, taskWorktrees: true)
        #expect(ExecutionPolicySection.workspaceChoices(old, keeping: nil) == [.snapshot, .gitWorktree])
        #expect(ExecutionPolicySection.workspaceChoices(old, keeping: .isolated) == [.snapshot, .gitWorktree, .isolated])
        #expect(ExecutionPolicySection.workspaceChoices(try support(), keeping: .unknown("vm")).last == .unknown("vm"))
        #expect(ExecutionPolicySection.byteChoices(keeping: 5000, within: 1024...65_536) == [5000, 16_384, 32_768, 65_536])
        #expect(ExecutionPolicySection.byteChoices(keeping: 262_144, within: 1024...65_536).last == 262_144)
    }

    @Test func pinStatusShowsSavedPinsAndWhyOthersCannotBePinned() {
        let short = WorkerPinCheck.Row(provider: .claude, display: "2.1", detail: "ok", available: true, pin: nil)
        let missing = WorkerPinCheck.Row(provider: .agy, display: "", detail: "No CLI", available: false, pin: nil)
        #expect(ExecutionPolicySection.pinStatus(saved: "offline 1.0", row: nil, checked: false, confirmed: false)
                    .contains("chưa kiểm lại"))
        #expect(ExecutionPolicySection.pinStatus(saved: "offline 1.0", row: nil, checked: true, confirmed: false)
                    .contains("không khớp"))
        #expect(ExecutionPolicySection.pinStatus(saved: nil, row: short, checked: true, confirmed: false).contains("không ghim được"))
        #expect(ExecutionPolicySection.pinStatus(saved: nil, row: missing, checked: true, confirmed: false).contains("No CLI"))
        #expect(ExecutionPolicySection.pinStatus(saved: nil, row: nil, checked: false, confirmed: false) == "Chưa kiểm tra phiên bản")
    }

    @Test func regressedEditorShowsRecoveryAndPreservesSavedVersion() {
        let row = WorkerPinCheck.Row(provider: .claude, display: "2.1.347 (Claude Code)", detail: "ok",
                                     available: true, pin: nil)
        for saved in [nil, "2.1.353 (Claude Code)"] {
            let text = ExecutionPolicySection.pinStatus(saved: saved, row: row, checked: true, confirmed: false)
            #expect(text.contains("2.1.347") && text.contains("cập nhật CLI"))
            if let saved { #expect(text.contains("Đã ghim “\(saved)”")) }
        }
    }

    @Test func editorFitsTheNarrowDetailColumn() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let support = try support()
        let policy = artifacts
        let host = NSHostingController(rootView: Form {
            ExecutionPolicySection(policy: .constant(policy), mode: .coordinate, providers: [.claude, .agy], support: support)
        }.formStyle(.grouped))
        let width = host.sizeThatFits(in: CGSize(width: 1, height: 2000)).width
        #expect(width <= DiscoveryLayoutTests.narrowDetail, "policy editor needs \(width) pt")
    }
}

/// Regression from the I4C screen check: limit pickers and pin checkboxes in one section need distinct identities.
@Suite struct WorkerPolicyRowIdentityTests {
    @Test func limitAndPinRowsNeverShareAnIdentity() {
        let ids = Runtime.allCases.map(\.limitRowID) + Runtime.allCases.map(\.pinRowID)
        #expect(Set(ids).count == ids.count)
    }
}

/// I4C walkthrough: a reviewed 9,622-byte limit read as "9 KiB", so the person could not confirm the exact value.
@MainActor
@Suite struct ReviewedByteLimitTests {
    @Test func reviewedLimitsKeepEveryByte() {
        #expect(ExecutionText.exactBytes(9622) == "9.622 byte")
        #expect(ExecutionText.exactBytes(5000) == "5.000 byte")
        #expect(ExecutionText.exactBytes(1023) == "1.023 byte")
        #expect(ExecutionText.exactBytes(65_536) == "64 KiB")
        #expect(ExecutionText.exactBytes(1_049_600) == "1.049.600 byte")
        #expect(ExecutionText.exactBytes(4_194_304) == "4 MiB")
        let policy = CoreIPC.ExecutionPolicy(maxWorkerBytes: 9622)
        let rows = Dictionary(uniqueKeysWithValues: ExecutionPolicySummary.rows(policy))
        #expect(rows["Giới hạn đầu vào"] == "9.622 byte")
    }
}
