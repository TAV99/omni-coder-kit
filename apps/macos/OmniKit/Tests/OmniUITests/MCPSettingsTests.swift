import AppKit
import Foundation
import SwiftUI
import Testing
@testable import OmniCore
@testable import OmniUI

struct MCPSettingsTests {
    private let source = #"""
    {"limit":3,"servers":[
      {"id":"docs","name":"Documentation","origin":"Claude Code","url":"https://example.org/mcp","args":[],
       "env":[],"headers":["Authorization"],"pin":"abc","standing_eligible":true,"enabled":true,"roles":["lead","worker"],
       "grants":[{"operation":"search","role":"lead"},{"operation":"search","role":"reviewer"},{"operation":"publish","role":"lead"}],
       "tools":[{"name":"search","read_only":true,"description":"Search language and framework references.","input_schema":{"type":"object"}},
                {"name":"publish","read_only":false,"description":"Publish a documentation page.","input_schema":{"type":"object"}}]}],
     "found":[{"id":"local","name":"Local reference","origin":"Codex","command":"/usr/local/bin/node","args":["/opt/docs.js"],
       "env":[],"headers":[],"pin":"xyz","enabled":false,"roles":[],"tools":[],"grants":[]}]}
    """#

    private func inventory() throws -> CoreIPC.MCPInventory {
        try RPC.decoder().decode(CoreIPC.MCPInventory.self, from: Data(source.utf8))
    }

    @Test func standingGrantsRequireBothReadOnlyAndRole() throws {
        let entries = try inventory()
        let server = try #require(entries.servers.first)
        #expect(server.permits(.lead, operation: "search"))
        #expect(!server.permits(.reviewer, operation: "search"))
        #expect(!server.permits(.worker, operation: "search"))
        #expect(!server.permits(.lead, operation: "publish"))
        #expect(entries.found.first?.enabled == false)
        let dynamic = source.replacingOccurrences(of: #""standing_eligible":true,"#, with: "")
        let old = try RPC.decoder().decode(CoreIPC.MCPInventory.self, from: Data(dynamic.utf8))
        #expect(old.servers.first?.permits(.lead, operation: "search") == false)
        let bad = source.replacingOccurrences(of: #""read_only":true"#, with: #""read_only":null"#)
        #expect(throws: DecodingError.self) {
            try RPC.decoder().decode(CoreIPC.MCPInventory.self, from: Data(bad.utf8))
        }
    }

    @Test func revocationBindsServerVersionAndRole() throws {
        let server = try #require(inventory().servers.first)
        let request = CoreIPC.MCPChange(project: "/tmp/test", action: .grant, server: server,
                                         role: .lead, operation: "search", enabled: false)
        let body = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
        #expect(body["action"]?.string == "grant")
        #expect(body["enabled"]?.bool == false)
        #expect(body["project"]?.string == "/tmp/test")
        #expect(body["id"]?.string == "docs")
        #expect(body["pin"]?.string == "abc")
        #expect(body["role"]?.string == "lead")
        #expect(body["operation"]?.string == "search")
        #expect(body["value"] == nil)
    }

    @MainActor @Test func renderProjectTools() throws {
        let content = MCPSettingsContent(project: "/tmp/test", inventory: try inventory(), send: { _ in })
            .frame(width: 680).padding(24).background(Color(nsColor: .windowBackgroundColor))
        let view = NSHostingView(rootView: content)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        #expect(view.bounds.width == 728)
        #expect(view.bounds.height > 350 && view.bounds.height < 1200)
        if let path = ProcessInfo.processInfo.environment["OMNI_TEST_MCP_RENDER"] {
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
        }
    }
}
