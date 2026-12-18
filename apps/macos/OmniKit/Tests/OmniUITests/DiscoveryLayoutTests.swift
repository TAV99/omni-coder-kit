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

    private func discoveryView(project: String) throws -> DiscoveryView {
        let health = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":1,"running":0,"version":"0.1.0","methods":["v1.approve_plan","v1.decide_candidate","v1.discovery_open","v1.discovery_list","v1.discovery_read","v1.discovery_send","v1.discovery_cancel","v1.discovery_rename","v1.discovery_fork","v1.discovery_archive","v1.discovery_search"]}"#.utf8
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

    @Test func headerFoldsThreadActionsInTheNarrowDetailColumn() {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let threads = [
            CoreIPC.DiscoveryThreadSummary(thread: 2, version: 4, provider: .codex, title: "P5B thread (nhánh) with a longer title"),
            CoreIPC.DiscoveryThreadSummary(thread: 1, version: 4, provider: .claude, title: "P5B thread"),
        ]
        let header = DiscoveryHeader(
            projectName: "a-project-with-a-long-name",
            projectPath: "/private/tmp/a-project-with-a-long-name",
            threads: threads,
            currentTitle: threads[0].title,
            threadActions: .init(canEdit: true, isArchived: false, canArchive: true, archiveHelp: ""),
            canSendCommands: true,
            canOpenThread: true,
            renameDraft: .constant(nil),
            forkDraft: .constant(nil)
        )
        let host = NSHostingController(rootView: header)
        let narrow = host.sizeThatFits(in: CGSize(width: 1, height: 200)).width
        #expect(narrow <= Self.narrowDetail, "header needs \(narrow) pt")
        // With room to spare, every action is a button again.
        let wide = host.sizeThatFits(in: CGSize(width: 2000, height: 200)).width
        #expect(wide > Self.narrowDetail)
    }
}
