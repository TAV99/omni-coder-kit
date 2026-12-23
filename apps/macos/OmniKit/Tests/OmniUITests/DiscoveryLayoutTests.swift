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

    private func discoveryView(project: String, catalog: Bool = false) throws -> DiscoveryView {
        let catalogMethods = catalog ? #","v1.models","v1.cli_status""# : ""
        let health = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            (#"{"protocol":1,"pid":1,"running":0,"version":"0.1.0","methods":["v1.approve_plan","v1.decide_candidate","v1.discovery_open","v1.discovery_list","v1.discovery_read","v1.discovery_send","v1.discovery_cancel","v1.discovery_rename","v1.discovery_fork","v1.discovery_archive","v1.discovery_search""# + catalogMethods + "]}").utf8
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
}
