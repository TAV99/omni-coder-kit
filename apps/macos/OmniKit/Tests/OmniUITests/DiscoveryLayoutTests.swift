import AppKit
import Foundation
@testable import OmniCore
import OmniMock
import SwiftUI
import Testing
@testable import OmniUI

/// Width checks for the discovery screen in the narrowest detail column: a 1024 pt window
/// with the sidebar and the inspector open leaves about 450 pt.
@MainActor
@Suite struct DiscoveryLayoutTests {
    static let narrowDetail: CGFloat = 440
    /// What a card gets there, inside the page margins.
    static let narrowCard = narrowDetail - 2 * Metrics.contentPadding

    private func discoveryView(project: String, catalog: Bool = false, choices: Bool = false) throws -> DiscoveryView {
        var catalogMethods = catalog ? #","v1.models","v1.cli_status""# : ""
        if choices {
            catalogMethods += #","v1.design_propose","v1.design_edit","v1.design_decide","v1.team_propose","v1.design_start_plan","v1.thread_note""#
        }
        let extra = choices ? #","conversation_capabilities":{"version":1,"direct":true,"change_lead":true,"note":true,"team_lead":["conversation","preset"],"read_scopes":["project","all"]}"# : ""
        let health = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            (#"{"protocol":1,"pid":1,"running":0,"version":"0.1.0","methods":["v1.approve_plan","v1.decide_candidate","v1.discovery_open","v1.discovery_list","v1.discovery_read","v1.discovery_send","v1.discovery_cancel","v1.discovery_rename","v1.discovery_fork","v1.discovery_archive","v1.discovery_search""# + catalogMethods + "]\(extra)}").utf8
        ))
        let home = URL(filePath: "/private/tmp/omni-layout-unused")
        let client = RustCoreClient(health: health, home: home)
        let url = URL(filePath: "/private/tmp/\(project)")
        let session = try RustSession(client: client, project: url, preset: "", team: [])
        let model = AppModel(core: MockCore(scenario: .atlasMain, speed: .instant))
        let workspace = WorkspaceModel(session: session, model: model, project: url)
        let discovery = DiscoverySession(client: client, project: url.path)
        return DiscoveryView(workspace: workspace, session: discovery, canSendCommands: true)
    }

    @Test func startScreenFitsTheNarrowDetailColumn() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingController(rootView: try discoveryView(project: "project"))
        let width = host.sizeThatFits(in: CGSize(width: 1, height: 900)).width
        #expect(width <= Self.narrowDetail, "start screen needs \(width) pt")
    }

    /// The run window's columns: sidebar, detail and inspector, with their width limits.
    private struct SplitWindow<Detail: View>: View {
        let detail: Detail
        var body: some View {
            NavigationSplitView {
                List { Text("Sidebar") }
                    .navigationSplitViewColumnWidth(min: 200, ideal: Metrics.sidebarWidth, max: 300)
            } detail: {
                detail.inspector(isPresented: .constant(true)) {
                    Color.clear.inspectorColumnWidth(min: 300, ideal: Metrics.inspectorWidth, max: 440)
                }
            }
        }
    }

    /// Width of a 1024 pt window after AppKit lays out the split view around `detail`.
    private func windowWidth(around detail: some View) async -> CGFloat {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 772),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SplitWindow(detail: detail))
        window.setContentSize(NSSize(width: 1024, height: 772))
        window.orderFrontRegardless()
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(25))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        defer { window.close() }
        return window.frame.width
    }

    // A minimum below 440 pt is not enough: AppKit controls inside the page can still force the
    // split view wider. The labelled segmented picker grew the window to 1243 pt and pushed the
    // sidebar off its left edge (P16 desktop check, 2026-12-19).
    @Test func startScreenKeepsTheRunWindowAtItsMinimumWidth() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        #expect(await windowWidth(around: Color.clear) == 1024)
        let width = await windowWidth(around: try discoveryView(project: "project"))
        #expect(width == 1024, "the split view grew the window to \(width) pt")
    }

    // The catalog model and effort pickers narrowed the sidebar by about 11 pt in the
    // CLI-check screen check (2026-12-20).
    @Test func catalogPickersKeepTheRunWindowAtItsMinimumWidth() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let view = try discoveryView(project: "project", catalog: true)
        #expect(view.workspace.client.supportsModelCatalog)
        let width = await windowWidth(around: view)
        #expect(width == 1024, "the split view grew the window to \(width) pt")
        let fits = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1, height: 900)).width
        #expect(fits <= Self.narrowDetail, "start screen needs \(fits) pt")
    }

    // K3b puts chat or team, the team and the CLI in one row of the box.
    @Test func theChoicesInTheBoxFitTheNarrowDetailColumn() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        for destination in [DiscoverySession.Destination.chat, .team] {
            let view = try discoveryView(project: "mot-du-an-co-ten-kha-dai-de-thu", catalog: true, choices: true)
            #expect(view.session.offersDestination)
            view.session.destination = destination
            view.session.use(.init(provider: .agy, model: "gemini-hydrogen-preview", effort: "high"))
            let fits = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1, height: 900)).width
            #expect(fits <= Self.narrowDetail, "the message box needs \(fits) pt")
            let width = await windowWidth(around: view)
            #expect(width == 1024, "the split view grew the window to \(width) pt")
        }
    }

    // Text that wraps in a very narrow column asks for a very tall one, and the split view then
    // grows past the window and pushes the sidebar's rows out of sight (chat home check, 2026-12-22).
    @Test func aNewConversationNeverNeedsMoreHeightThanTheWindow() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let page = try discoveryView(project: "project")
        let pageHeight = NSHostingController(rootView: page).sizeThatFits(in: CGSize(width: 1, height: 1)).height
        #expect(pageHeight <= 480, "the page needs \(pageHeight) pt")
        let composer = DiscoveryComposer(session: page.session, canSendCommands: true)
        let composerHeight = NSHostingController(rootView: composer).sizeThatFits(in: CGSize(width: 1, height: 1)).height
        #expect(composerHeight <= 240, "the message box needs \(composerHeight) pt")
    }

    // A team is only asked of someone who wants one, and never carried over to another conversation.
    @Test func setUpOpensOnlyWhenATeamIsPickedAndOtherConversationsStartWithChat() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        var view = try discoveryView(project: "project", choices: true)
        var opened: [SettingsPage] = []
        view.openSettings = { opened.append($0) }
        #expect(view.workspace.teams.isEmpty && view.session.destination == .chat)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 780, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<8 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        try await settle()
        #expect(opened.isEmpty)
        view.session.destination = .team
        try await settle()
        #expect(opened == [.team])

        func page(_ thread: Int) throws -> CoreIPC.DiscoverySnapshot {
            try RPC.decoder().decode(CoreIPC.DiscoverySnapshot.self, from: Data(#"{"thread":\#(thread),"version":0,"project":"/private/tmp/project","provider":"claude","model":"","pending":false,"archived":false,"approved":false,"has_chat":false,"entries":[]}"#.utf8))
        }
        view.session.show(page: try page(1))
        #expect(view.session.destination == .chat)
        view.session.destination = .team
        view.session.show(page: try page(2))
        #expect(view.session.destination == .chat)
        view.session.destination = .team
        view.session.show(page: try page(1))
        #expect(view.session.destination == .chat)
        #expect(opened.allSatisfy { $0 == .team })
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
    }

    /// Whether anything is drawn in the visible part: a blank page has one colour.
    private func isBlank(_ scroll: NSScrollView) throws -> Bool {
        let clip = scroll.contentView, area = clip.bounds.insetBy(dx: 40, dy: 40)
        let picture = try #require(clip.bitmapImageRepForCachingDisplay(in: area))
        clip.cacheDisplay(in: area, to: picture)
        let first = picture.colorAt(x: 0, y: 0)
        for y in stride(from: 0, to: picture.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: picture.pixelsWide, by: 3) where picture.colorAt(x: x, y: y) != first { return false }
        }
        return true
    }

    // A lazy list guessed the height of rows it had not drawn. Next to a very long reply the guess was far too
    // high, and the end of the conversation was an empty page (K3b screen check, 2026-12-24).
    @Test func theEndOfAConversationWithALongReplyIsNotBlank() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let view = try discoveryView(project: "project", choices: true)
        let long = String(repeating: "Giỏ hàng giữ danh sách sản phẩm và số lượng, tính lại tổng sau mỗi thay đổi.\\n\\n", count: 800)
        // Short lines make a block of many lines, so its height is far from that of a block of prose.
        let code = String(repeating: "  a += 1\\n", count: 1500)
        let entries = (1...8).map { version in
            #"{"version":\#(version),"op":"discovery_send","input":{"text":"Câu hỏi \#(version)"},"output":{"reply":"\#(version == 7 ? long : version == 3 ? code : "Ngắn.")"},"state":"done","at":1,"run_id":null}"#
        }
        let page = #"{"thread":1,"version":8,"project":"/private/tmp/project","provider":"claude","model":"","pending":false,"archived":false,"approved":false,"has_chat":true,"entries":[\#(entries.joined(separator: ","))]}"#
        view.session.show(page: try RPC.decoder().decode(CoreIPC.DiscoverySnapshot.self, from: Data(page.utf8)))
        #expect(view.session.talk.count == 8)

        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 780, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<8 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        try await settle()
        let content = try #require(window.contentView)
        let scroll = try #require(scrollView(in: content))
        func jump(to y: CGFloat) async throws {
            scroll.contentView.scroll(to: .init(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle()
        }
        func bottom() -> CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height }
        func check(_ place: String) throws {
            #expect(try !isBlank(scroll), "\(place): \(scroll.documentView?.frame.height ?? 0) pt, at \(scroll.contentView.bounds.minY)")
        }
        try check("open")
        for part in [0, 1, 0.5, 1, 0.1, 0.9, 0, 1] {
            try await jump(to: bottom() * part)
            try check("at \(part)")
        }
    }
}
