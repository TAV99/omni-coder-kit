import Foundation
import Testing
@testable import OmniCore

/// K3a: what the app shows while a CLI is still writing.
@Suite struct LiveReplyTests {
    private let start = Date(timeIntervalSince1970: 1000)

    private func read(_ generation: Int, _ revision: Int, _ state: String, text: String = "", thinking: String = "",
                      version: Int64 = 3) throws -> CoreIPC.DiscoveryPreview {
        let fields: [String: Any] = ["thread": 1, "version": version, "generation": generation, "revision": revision,
                                     "state": state, "text": text, "thinking": thinking]
        return try RPC.decoder().decode(CoreIPC.DiscoveryPreview.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func health(_ extra: String, methods: String = #""v1.discovery_preview""#) throws -> CoreIPC.Health {
        try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":1,"running":0,"version":"1","methods":[\#(methods)]\#(extra)}"#.utf8))
    }

    @Test func liveRepliesNeedTheMethodAndAKnownVersion() throws {
        let known = #","discovery_preview_capabilities":{"version":1,"text":["claude","agy"],"thinking":["claude","codex"]}"#
        #expect(RustCoreClient.supportsDiscoveryPreview(try health(known)))
        #expect(!RustCoreClient.supportsDiscoveryPreview(try health("")))
        #expect(!RustCoreClient.supportsDiscoveryPreview(try health(known, methods: "")))
        #expect(!RustCoreClient.supportsDiscoveryPreview(try health(#","discovery_preview_capabilities":{"version":2}"#)))
        #expect(!RustCoreClient.supportsDiscoveryPreview(try health(#","discovery_preview_capabilities":[]"#)))
    }

    @Test func aTurnThinksThenAnswers() throws {
        var turn = LiveTurn(thread: 1, version: 3)
        #expect(turn.phase == .waiting && turn.thought == nil)
        turn.apply(try read(1, 0, "waiting"), at: start)
        turn.apply(try read(1, 1, "thinking", thinking: "Xem câu hỏi"), at: start.addingTimeInterval(1))
        #expect(turn.phase == .thinking)
        turn.apply(try read(1, 2, "answering", text: "Xin", thinking: "Xem câu hỏi"), at: start.addingTimeInterval(7))
        turn.apply(try read(1, 3, "complete", text: "Xin chào", thinking: "Xem câu hỏi"), at: start.addingTimeInterval(30))
        #expect(turn.phase == .complete && turn.text == "Xin chào")
        // Writing the answer is not thinking time.
        #expect(turn.thought == .init(text: "Xem câu hỏi", seconds: 6))
    }

    @Test func olderAndForeignReadsChangeNothing() throws {
        var turn = LiveTurn(thread: 1, version: 3)
        turn.apply(try read(2, 5, "answering", text: "mới"))
        for stale in [try read(2, 5, "answering", text: "cũ"), try read(2, 4, "answering", text: "cũ"),
                      try read(1, 9, "answering", text: "cũ"), try read(3, 1, "answering", text: "cũ", version: 4)] {
            let changed = turn.apply(stale)
            #expect(!changed)
        }
        #expect(turn.text == "mới")
    }

    @Test func reasoningSurvivesAProjectRead() throws {
        var turn = LiveTurn(thread: 1, version: 3)
        turn.apply(try read(1, 1, "thinking", thinking: "Cần xem tệp"))
        turn.apply(try read(1, 2, "reading", thinking: "Cần xem tệp"))
        #expect(turn.phase == .reading)
        turn.apply(try read(2, 3, "waiting"))
        #expect(turn.thinking == "Cần xem tệp" && turn.text.isEmpty)
        turn.apply(try read(2, 4, "thinking", thinking: "Đã rõ"))
        #expect(turn.thinking == "Cần xem tệp\n\nĐã rõ")
    }

    @Test func aPreviewTurnedOffHidesItsText() throws {
        var turn = LiveTurn(thread: 1, version: 3)
        turn.apply(try read(1, 1, "answering", text: "nửa câu", thinking: "nghĩ"))
        turn.apply(try read(1, 2, "unavailable"))
        #expect(turn.phase == .waiting && turn.text.isEmpty && turn.thinking.isEmpty && turn.thought == nil)
        // A state from a newer Core reads as waiting.
        turn.apply(try read(1, 3, "later"))
        #expect(turn.phase == .waiting)
    }

    @Test func aFailedTurnCarriesOnlyNumbers() throws {
        func entry(_ output: String) throws -> CoreIPC.DiscoveryEntry {
            try RPC.decoder().decode(CoreIPC.DiscoveryEntry.self, from: Data(
                #"{"version":1,"op":"send","input":{"text":"hi"},"output":\#(output),"state":"failed","at":1,"run_id":null}"#.utf8))
        }
        let denied = try entry(#"{"reason":"access_denied","exit":{"code":1,"signal":null,"stderr":"empty","stderr_bytes":0,"stdout_bytes":9,"api_status":403}}"#)
        #expect(denied.failureStatus == 403 && denied.failureExitCode == 1)
        let old = try entry(#"{"reason":"provider_error"}"#)
        #expect(old.failureStatus == nil && old.failureExitCode == nil)
    }
}
