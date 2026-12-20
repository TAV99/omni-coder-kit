import AppKit
import Foundation
import SwiftUI
import Testing
@testable import OmniCore
@testable import OmniUI

@MainActor
@Test func localDeliverySheetFitsWithFullDigests() throws {
    let json = """
    {"id":41,"status":"awaiting_human","state":"ready","can_commit":true,
    "project":"/Users/developer/Documents/Example Project",
    "branch":"codex/omni-41-12cd4567fe33","head":"\(String(repeating: "de71", count: 10))",
    "tested_digest":"\(String(repeating: "ab03", count: 16))",
    "digest":"\(String(repeating: "12cd4567fe33", count: 5))1234"}
    """
    let status = try RPC.decoder().decode(CoreIPC.GitStatus.self, from: Data(json.utf8))
    let plan = try #require(CoreIPC.LocalDelivery(status))
    let sheet = LocalDeliverySheet(plan: plan, cancel: {}, confirm: {})
    let renderer = ImageRenderer(content: sheet.background(Color(nsColor: .windowBackgroundColor)))
    let image = try #require(renderer.cgImage)
    #expect(image.width == 620)
    #expect(image.height > 220 && image.height < 600)
    if let path = ProcessInfo.processInfo.environment["OMNI_TEST_DELIVERY_RENDER"] {
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
    }
}
