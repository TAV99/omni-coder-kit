import AppKit
import OmniUI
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

    @Test @MainActor func startWindowKeepsItsFixedWidth() {
        let hosting = NSHostingView(rootView: ProjectStartView(presentsPicker: false))
        hosting.layoutSubtreeIfNeeded()
        #expect(hosting.fittingSize.width == 500)
        #expect(hosting.fittingSize.height > 0)
    }
}
