import Foundation
import Testing
@testable import OmniCore

/// K1: what the app shows about files the Lead read in a conversation.
@Suite struct ProjectReadTests {
    private func entry(_ reads: String?) throws -> CoreIPC.DiscoveryEntry {
        try RPC.decoder().decode(CoreIPC.DiscoveryEntry.self, from: Data(
            #"{"version":1,"op":"send","input":{"text":"hi"},"output":null,"state":"pending","at":1,"run_id":null\#(reads.map { #","reads":\#($0)"# } ?? "")}"#.utf8))
    }

    private func health(_ extra: String, methods: String = #""v1.project_read""#) throws -> CoreIPC.Health {
        try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":1,"running":0,"version":"1","methods":[\#(methods)]\#(extra)}"#.utf8))
    }

    @Test func readingNeedsTheMethodAndAKnownVersion() throws {
        let known = #","project_read_capabilities":{"version":1,"rounds":3,"bytes":49152}"#
        #expect(RustCoreClient.supportsProjectRead(try health(known)))
        #expect(!RustCoreClient.supportsProjectRead(try health("")))
        #expect(!RustCoreClient.supportsProjectRead(try health(known, methods: "")))
        #expect(!RustCoreClient.supportsProjectRead(try health(#","project_read_capabilities":{"version":2}"#)))
        #expect(!RustCoreClient.supportsProjectRead(try health(#","project_read_capabilities":[]"#)))
    }

    @Test func aTurnListsWhatWasRead() throws {
        #expect(try entry(nil).projectReads.isEmpty)
        // A record this build cannot read never hides the reply.
        #expect(try entry(#""later""#).projectReads.isEmpty)
        let reads = try entry(#"""
            [{"path":"src","operation":"list","bytes":0,"outcome_bytes":40},
             {"search":"checkout","operation":"search","bytes":0,"files":[{"path":"a.ts","from":1,"lines":9,"bytes":90,"digest":"x"},{"path":"b.ts","from":1,"lines":2,"bytes":20,"digest":"y"}]},
             {"path":"src/cart.ts","from":1,"lines":200,"bytes":4000,"digest":"z"},
             {"path":"src/cart.ts","from":201,"lines":1,"bytes":40,"digest":"w"}]
            """#).projectReads
        #expect(ProjectReadText.summary(reads) == "Đã đọc 1 tệp · tìm 1 lần · xem 1 thư mục")
        #expect(reads.map(ProjectReadText.row) == ["Danh sách thư mục src", "Tìm “checkout” trong 2 tệp",
                                                   "src/cart.ts · dòng 1–200", "src/cart.ts · dòng 201"])
        #expect(ProjectReadText.summary([]) == nil)
    }

    @Test func theProjectFolderItselfHasAName() throws {
        let reads = try entry(#"[{"path":".","operation":"list","bytes":0}]"#).projectReads
        #expect(reads.map(ProjectReadText.row) == ["Danh sách thư mục gốc của dự án"])
        #expect(ProjectReadText.summary(reads) == "Đã xem 1 thư mục")
    }

    @Test func theQuestionSaysWhereTheFilesGoAndWhatTheFilterCannotDo() {
        let text = ProjectReadText.question(lead: "Claude Code")
        #expect(text.contains("nhà cung cấp của Claude Code") && text.contains("không bắt được mọi trường hợp") && text.contains("Cài đặt"))
    }
}
