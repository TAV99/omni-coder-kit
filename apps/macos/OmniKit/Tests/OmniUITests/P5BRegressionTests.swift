import AppKit
import Foundation
import OmniCore
import OmniMock
import SwiftUI
import Testing
@testable import OmniUI

/// Regression tests for the three SwiftUI defects caught during Lead P5B offline desktop verification:
/// - L11: +240 pt window expansion when crossing `Metrics.compactWindowWidth` (1199 -> 1200 / 1201).
/// - L10: Fork/rename popovers starting with a disabled primary button despite a valid initial title.
/// - L01: Discovery question keyboard navigation and focus helpers.
@MainActor
@Suite struct P5BRegressionTests {
    @Test func runWindowResizeAcrossCompactThresholdDoesNotExpandBy240pt() async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let core = MockCore(scenario: .atlasMain, speed: .instant)
        let model = AppModel(core: core)
        let hosting = NSHostingView(rootView: RunWindow(model: model, projectName: "Offline"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: true
        )
        window.contentView = hosting
        defer { window.contentView = nil }

        let widths: [CGFloat] = [1400, 1024, 1199, 1200, 1200, 1366, 1199, 1201, 1366, 1400]
        for width in widths {
            window.setContentSize(NSSize(width: width, height: 760))
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            let settled = hosting.bounds.width
            #expect(
                abs(settled - width) <= 1.0,
                "Requested width \(width) settled at \(settled) (unexpected delta \(settled - width))"
            )
        }
    }

    @Test func forkAndRenamePopoversEnableSubmitImmediatelyForValidInitialTitles() {
        let validFork = ThreadForkPopover(
            atVersion: 2,
            initialTitle: "Hội thoại #1 (nhánh)",
            dismiss: {},
            onSubmit: { _ in }
        )
        #expect(validFork.canSubmit)

        let blankFork = ThreadForkPopover(
            atVersion: 2,
            initialTitle: "   ",
            dismiss: {},
            onSubmit: { _ in }
        )
        #expect(!blankFork.canSubmit)

        let validRename = ThreadRenamePopover(
            initialTitle: "Journey",
            dismiss: {},
            onSubmit: { _ in }
        )
        #expect(validRename.canSubmit)

        let emptyRename = ThreadRenamePopover(
            initialTitle: "",
            dismiss: {},
            onSubmit: { _ in }
        )
        #expect(!emptyRename.canSubmit)
    }

    @Test func questionDraftValidationCoversP2BriefSingleMultipleAndText() throws {
        let raw = #"""
        [
          {"id":"goal","type":"text","label":"Goal?","required":true},
          {"id":"target","type":"single","label":"Target?","required":true,"allow_other":false,
           "choices":[{"id":"mac","label":"Mac","recommended":true},{"id":"web","label":"Web","recommended":false}]},
          {"id":"extras","type":"multiple","label":"Extras?","required":false,"allow_other":true,
           "choices":[{"id":"docs","label":"Docs","recommended":false},{"id":"tests","label":"Tests","recommended":false}]}
        ]
        """#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let questions = try decoder.decode([CoreIPC.Question].self, from: Data(raw.utf8))

        var draft = QuestionDraft()
        #expect(draft.problems(for: questions).count == 2)

        draft.text["goal"] = "Offline keyboard flow"
        draft.selected["target"] = ["mac"]
        draft.selected["extras"] = ["docs", "tests"]
        #expect(draft.problems(for: questions).isEmpty)

        let answers = draft.answers(for: questions)
        #expect(answers.map(\.id) == ["goal", "target", "extras"])
        #expect(answers[0].text == "Offline keyboard flow")
        #expect(answers[1].selected == ["mac"])
        #expect(answers[2].selected == ["docs", "tests"])
    }
}
