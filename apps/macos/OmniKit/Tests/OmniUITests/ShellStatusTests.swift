import AppKit
import Foundation
import OmniCore
import Testing
@testable import OmniUI

struct ShellStatusTests {
    @Test(arguments: [
        ConnectionState.connected,
        .reconnecting(attempt: 2, snapshotAt: .now),
        .offline(reason: "socket closed"),
    ])
    func everyConnectionStateHasAWordAndASymbol(state: ConnectionState) {
        let status = ConnectionStatus(state)
        #expect(status.title.isEmpty == false)
        #expect(NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil) != nil)
    }

    @Test func reconnectingNamesTheAttempt() {
        #expect(ConnectionStatus(.reconnecting(attempt: 2, snapshotAt: .now)).title == "Đang kết nối lại · lần 2")
        #expect(ConnectionStatus(.connected).tone == .evidence)
        #expect(ConnectionStatus(.offline(reason: "x")).tone == .error)
    }

    @Test func runSymbolPrefersThePerson() {
        let scope = Scope(read: [], propose: [], denied: [])
        func task(_ state: TaskState) -> SquadTask {
            SquadTask(id: UUID().uuidString, title: "", role: "", runtime: .codex, model: "", attempt: 1, state: state, scope: scope, filesRead: [], draft: nil)
        }
        #expect(RunWindow.runSymbol(for: [task(.running(step: "draft")), task(.interrupted(reason: ""))]) == "person.fill")
        #expect(RunWindow.runSymbol(for: [task(.running(step: "draft")), task(.waiting)]) == "circle.dotted")
        #expect(RunWindow.runSymbol(for: [task(.waiting)]) == "clock")
    }

    @Test func emptyWindowAsksForAChoiceWhenRunsExist() {
        #expect(RunWindow.emptyRunState(hasRuns: false).title == "Chưa có run")
        #expect(RunWindow.emptyRunState(hasRuns: true).title == "Chưa chọn run")
        #expect(RunWindow.emptyRunState(hasRuns: true).detail.contains("thanh bên"))
    }

    @Test func tabsAreTasksActivityAndLead() {
        #expect(RunTab.allCases.map(\.title) == ["Tác vụ", "Hoạt động", "AI Lead"])
    }
}
