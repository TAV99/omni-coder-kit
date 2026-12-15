import Foundation
import Testing
@testable import OmniCore

struct IPCContractTests {
    @Test func responseRequiresMatchingEnvelopeAndNeverTreatsAnErrorAsSuccess() throws {
        func read(_ line: String) throws -> [String] {
            try RPC.decode(Data((line + "\n").utf8), id: "c1")
        }
        #expect(try read(#"{"jsonrpc":"2.0","id":"c1","result":["OK"]}"#) == ["OK"])
        for line in [
            #"{"jsonrpc":"2.0","id":1,"result":[]}"#,
            #"{"jsonrpc":"1.0","id":"c1","result":[]}"#,
            #"{"jsonrpc":"2.0","id":"c1","result":[],"error":{"code":-32000,"message":"no"}}"#,
            #"{"jsonrpc":"2.0","id":"c1"}"#
        ] {
            #expect(throws: IPCError.self) { try read(line) }
        }
        #expect(throws: IPCError.remote(code: -32000, message: "busy")) {
            try read(#"{"jsonrpc":"2.0","id":"c1","error":{"code":-32000,"message":"busy"}}"#)
        }
        #expect(throws: IPCError.self) {
            let _: [String] = try RPC.decode(Data(#"{"jsonrpc":"2.0","id":"c1","result":[]}"#.utf8), id: "c1")
        }
    }

    @Test func legacyGraphAndNewEventsRemainReadable() throws {
        let data = Data(#"{"id":2,"status":"awaiting_human","attempt":1,"tasks":[{"id":"T","worker":"A","task":"add","writes":["a.js"],"depends_on":[],"wave":1,"status":"completed"}],"shared_files":{},"workspace_digest":"abc"}"#.utf8)
        let graph = try RPC.decoder().decode(CoreIPC.Graph.self, from: data)
        #expect(graph.tasks.first?.executor == "A")
        #expect(graph.tasks.first?.reused == false)
        #expect(graph.revision == nil)
        let events = try RPC.decoder().decode([CoreIPC.Event].self, from: Data(#"[{"seq":3,"phase":"cook","agent":"A","kind":"task_completed","message":"{\"id\":\"t1\",\"checkpoint\":\"PRIVATE\"}","at":1800000000},{"seq":15,"phase":"future","agent":"Core","kind":"future_event","message":"hi","at":1800000001}]"#.utf8))
        #expect(events.first?.at == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(events.first?.taskID == "t1")
        #expect(events.last?.kind == "future_event")
        var cursor = CoreIPC.Cursor(runID: 2)
        #expect(try cursor.consume(events, runID: 2, through: 15).count == 2)
        #expect(try cursor.consume(events, runID: 2, through: 15).isEmpty)
        #expect(throws: IPCError.self) { try cursor.consume(events, runID: 3, through: 15) }
        #expect(cursor.after == 15)
    }

    @Test func noPaidSubmissionAndNoPretendPlanGate() throws {
        let health = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":22,"running":0,"version":"0.1.0"}"#.utf8))
        #expect(!health.supports("v1.snapshot"))
        #expect(!health.supports("v1.approve_plan"))
        let paid = try RPC.decoder().decode(CoreIPC.Agent.self, from: Data(#"{"name":"Worker","role":"worker","provider":"codex","connection":"api","permission":"prompt"}"#.utf8))
        #expect(throws: IPCError.cliOnly) { try CoreIPC.requireCLI([paid]) }
    }
}
