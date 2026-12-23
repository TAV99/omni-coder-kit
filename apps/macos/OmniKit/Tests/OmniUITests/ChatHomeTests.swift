import AppKit
import Foundation
@testable import OmniCore
import OmniMock
import SwiftUI
import Testing
@testable import OmniUI

/// The chat home: titles, the Lead it starts with, and what the sidebar lists.
@Suite struct ChatHomeTests {
    @Test func titlesComeFromTheFirstLine() {
        #expect(DiscoverySession.title(from: "  Thêm xuất PDF  \nchi tiết") == "Thêm xuất PDF")
        let long = DiscoverySession.title(from: "Thêm nút xuất hóa đơn PDF cho mọi đơn hàng đã thanh toán ở trang quản trị cửa hàng")
        #expect(long.hasSuffix("…") && long.count <= 61 && RustCoreClient.validThreadTitle(long))
        #expect(!long.dropLast().hasSuffix(" "))
        #expect(RustCoreClient.validThreadTitle(DiscoverySession.title(from: "a\tb\u{7}c")))
        #expect(RustCoreClient.validThreadTitle(DiscoverySession.title(from: String(repeating: "👩‍👩‍👧‍👦", count: 90))))
    }

    private func report(_ states: [Runtime: String]) throws -> CoreIPC.CLIStatusReport {
        let rows = Runtime.allCases.map { runtime in
            #"{"provider":"\#(runtime.rawValue)","executable":null,"version":"","state":"\#(states[runtime] ?? "not_installed")","reason":"","sign_in_command":[],"worker_pin_eligible":false}"#
        }
        return try RPC.decoder().decode(CoreIPC.CLIStatusReport.self,
                                        from: Data(#"{"has_checked":true,"checked_at":1,"rows":[\#(rows.joined(separator: ","))]}"#.utf8))
    }

    @Test func theLeadIsTheLastOneUsedThenTheFirstReady() throws {
        let ready = try report([.claude: "ready", .codex: "signed_out"])
        #expect(ChatDefaults.lead(saved: nil, status: ready) == .init(provider: .claude, model: ""))
        #expect(ChatDefaults.lead(saved: nil, status: nil) == .init(provider: .codex, model: ""))
        let saved = CoreIPC.LeadRequirement(provider: .codex, model: "m", effort: "high")
        // A saved Lead stays even when its CLI needs a sign-in: the composer says so instead of switching.
        #expect(ChatDefaults.lead(saved: saved, status: ready) == saved)
    }

    @Test func theLastLeadIsKeptPerProject() throws {
        let name = "omni-chat-defaults-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        #expect(ChatDefaults.load(project: "/a", from: store) == nil)
        let lead = CoreIPC.LeadRequirement(provider: .agy, model: "x", effort: "")
        ChatDefaults(lead: lead, team: "Đội A").save(project: "/a", in: store)
        #expect(ChatDefaults.load(project: "/a", from: store) == ChatDefaults(lead: lead, team: "Đội A"))
        #expect(ChatDefaults.load(project: "/b", from: store) == nil)
    }

    @Test func theComposerNamesACLIThatIsNotReady() throws {
        let status = try report([.claude: "ready", .codex: "signed_out"])
        #expect(ChatDefaults.warning(.claude, status: status) == nil)
        #expect(ChatDefaults.warning(.codex, status: status)?.contains("chưa đăng nhập") == true)
        #expect(ChatDefaults.warning(.agy, status: status)?.contains("chưa cài") == true)
        #expect(ChatDefaults.warning(.agy, status: nil) == nil)
    }

    @Test func realWindowsKeepSettingsOutOfTheSidebar() {
        #expect(SettingsPage.pages(gateway: false, memory: false, reading: false) == [.team, .cli, .extensions])
        #expect(SettingsPage.pages(gateway: true, memory: true, reading: true) == [.team, .cli, .extensions, .tools, .memory, .privacy])
        #expect(!RunWindow.showsInspector(for: .newChat) && !RunWindow.showsInspector(for: .thread(1)))
        #expect(RunWindow.showsInspector(for: .run("1")))
    }

    @Test func theSidebarShortensLongLists() {
        #expect(SidebarView.shown(Array(1...6), all: false, keep: nil) == Array(1...6))
        #expect(SidebarView.shown(Array(1...20), all: false, keep: nil) == Array(1...8))
        #expect(SidebarView.shown(Array(1...20), all: true, keep: nil) == Array(1...20))
        // The open item never disappears from its own list.
        #expect(SidebarView.shown(Array(1...20), all: false, keep: 15) == Array(1...8) + [15])
    }

    @Test func theHandoverCardWaitsUntilThereIsSomethingToHandOver() {
        #expect(HandoverCard.Stage(hasDesign: false, editing: false, run: nil) == .invitation)
        #expect(HandoverCard.Stage(hasDesign: true, editing: false, run: nil) == .card)
        #expect(HandoverCard.Stage(hasDesign: false, editing: true, run: nil) == .card)
        #expect(HandoverCard.Stage(hasDesign: true, editing: false, run: 7) == .handedOver(7))
        // Editing after a hand-over prepares a new one.
        #expect(HandoverCard.Stage(hasDesign: true, editing: true, run: 7) == .card)
    }

    @Test func aPickedTeamBringsItsOwnLead() {
        var lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: .claude)
        lead.model = "sonnet"
        let worker = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .codex)
        #expect(ChatDefaults.lead(of: [worker, lead]) == .init(provider: .claude, model: "sonnet"))
        #expect(ChatDefaults.lead(of: [worker]) == nil)
        #expect(ChatDefaults.lead(of: nil) == nil)
    }
}
