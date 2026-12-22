import AppKit
import Foundation
import OmniCore
@testable import OmniUI
import SwiftUI
import Testing

@Suite struct LaunchStartTests {
    @Test func betaOpensTheProjectPickerInsteadOfTheSample() {
        #expect(LaunchStart.resolve(bundleID: "dev.omni.native.beta", environment: [:]) == .projectPicker)
    }

    @Test func otherBuildsKeepTheSamplePreview() {
        #expect(LaunchStart.resolve(bundleID: "dev.omni.native", environment: [:]) == .sample)
        #expect(LaunchStart.resolve(bundleID: nil, environment: [:]) == .sample)
    }

    @Test func launchVariablesWinInEveryBuild() {
        for bundle in ["dev.omni.native", "dev.omni.native.beta"] {
            #expect(LaunchStart.resolve(bundleID: bundle, environment: ["OMNI_NATIVE_RUN_ID": "1"]) == .launchVariables)
            #expect(LaunchStart.resolve(bundleID: bundle, environment: ["OMNI_NATIVE_PROJECT": "/p"]) == .launchVariables)
        }
    }

    @Test func theLastProjectReopensWhileItsFolderExists() throws {
        let name = "omni-last-project-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        #expect(LastProject.load(from: store) == nil)
        let folder = URL(filePath: "/private/tmp").appendingPathComponent("last-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        LastProject.save(folder.path, in: store)
        #expect(LastProject.load(from: store)?.path == folder.path)
        try FileManager.default.removeItem(at: folder)
        #expect(LastProject.load(from: store) == nil)
    }

    @Test func onlyAnActiveRunReopensByItself() {
        for status in ["running", "paused", "cancelling", "awaiting_human"] { #expect(RustWindow.reopens(status)) }
        for status in ["integrated", "failed", "cancelled", "rejected", "interrupted"] { #expect(!RustWindow.reopens(status)) }
    }

    @Test @MainActor func startWindowFitsBothBeforeAndAfterTheCheck() throws {
        let model = StartModel(connect: { throw IPCError.transport(ECONNREFUSED) })
        let hosting = NSHostingView(rootView: ProjectStartView(model: model, openProject: { _ in }))
        hosting.layoutSubtreeIfNeeded()
        #expect(hosting.fittingSize.width <= 1024 && hosting.fittingSize.height > 0)
    }

    @Test @MainActor func aFailedStartIsShownAndRetried() async {
        var calls = 0
        let model = StartModel(connect: { calls += 1; throw IPCError.transport(ECONNREFUSED) })
        await model.prepare()
        guard case .failed = model.phase else { Issue.record("expected a failure"); return }
        // Retrying only returns to the page; the page prepares once when it appears.
        model.retry()
        #expect(model.phase == .starting && calls == 1)
        await model.prepare()
        #expect(calls == 2)
    }
}
