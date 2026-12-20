import Foundation
import OmniCore
import Testing
@testable import OmniUI

struct ReviewDiffTests {
    let diff = ReviewDiff(path: "src/file.swift", patch: """
    --- a/file
    +++ b/file
    @@ -8,3 +10,2 @@
     context
    --- old
    -extra
    +++ new
    @@ -99 +100 @@
    -last
    +end
    \\ No newline at end of file
    """)

    @Test func preservesHunkCoordinates() {
        let rows = diff.rows(split: false, query: "")
        #expect(rows[0].left?.old == nil && rows[1].left?.new == nil)
        #expect(rows[3].left?.old == 8 && rows[3].left?.new == 10)
        #expect(rows[4].left?.old == 9 && rows[4].left?.new == nil)
        #expect(rows[6].left?.new == 11)
        #expect(rows[8].left?.old == 99 && rows[9].left?.new == 100)
        #expect(rows.last?.left?.new == nil)
    }

    @Test func splitSearchKeepsCounterpart() {
        let rows = diff.rows(split: true, query: "FILE.swift")
        #expect(rows[4].left?.old == 9 && rows[4].right?.new == 11)
        #expect(rows[5].left?.old == 10 && rows[5].right == nil)
        #expect(diff.rows(split: true, query: "NEW").first == rows[4])
        #expect(diff.rows(split: true, query: "missing").isEmpty)
    }

    @Test func branchRequiresCurrentMatchingReceipt() throws {
        func branch(state: String = "committed", id: String = "2", digest: String = "ok") throws -> String? {
            let json = """
            {"id":2,"status":"awaiting_human","state":"\(state)","canCommit":false,
             "branch":"topic","digest":"ok","baseHead":"old","commit":"new"}
            """
            let git = try JSONDecoder().decode(CoreIPC.GitStatus.self, from: Data(json.utf8))
            return ReviewDiff.branch(git, runID: id, reviewedDigest: digest)
        }
        #expect(try branch() == "topic · old → new")
        #expect(try branch(state: "branch_changed") == nil)
        #expect(try branch(id: "1") == nil)
        #expect(try branch(digest: "stale") == nil)
    }

    @Test func correctionPayloadDoesNotIncludeSource() throws {
        let chips = [
            InlineFeedback(seq: 7, path: "a.js", side: .old, line: 8, comment: "Keep this"),
            InlineFeedback(seq: 8, path: "b.js", side: .new, line: 1, comment: "Sửa \"abc\"\nở đây")
        ]
        struct Payload: Decodable { let note: String; let comments: [InlineFeedback] }
        let note = try InlineFeedback.note("Please check", comments: chips)
        let decoded = try JSONDecoder().decode(Payload.self, from: Data(note.utf8))
        #expect(decoded.note == "Please check" && decoded.comments == chips)
        #expect(try InlineFeedback.note("plain", comments: []) == "plain")
    }
}
