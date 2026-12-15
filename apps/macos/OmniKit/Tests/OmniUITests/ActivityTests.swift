import Foundation
import OmniCore
import Testing
@testable import OmniUI

struct ActivityTests {
    static func entries(_ count: Int) -> [LogEntry] {
        (0..<count).map { i in
            LogEntry(seq: UInt64(i + 1), at: Date(timeIntervalSince1970: Double(i)),
                     actor: i % 3 == 0 ? .role(name: "UI") : .role(name: "Auth"),
                     kind: i % 7 == 0 ? .error : .note, text: "dòng \(i)")
        }
    }

    @Test func filtersByActorKindAndText() {
        let all = Self.entries(30)
        #expect(ActivityFilter(actor: "UI").apply(all).allSatisfy { $0.actor == .role(name: "UI") })
        #expect(ActivityFilter(kind: .error).apply(all).count == 5)
        #expect(ActivityFilter(search: "dòng 2").apply(all).map(\.text) == ["dòng 2", "dòng 20", "dòng 21", "dòng 22", "dòng 23", "dòng 24", "dòng 25", "dòng 26", "dòng 27", "dòng 28", "dòng 29"])
    }

    @Test func filteringTenThousandEntriesStaysFast() {
        let all = Self.entries(10_000)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            _ = ActivityFilter(actor: "UI", kind: .note, search: "9").apply(all)
        }
        #expect(elapsed < .milliseconds(100))
    }

    @Test func unreadCountsEntriesAfterTheReadingPosition() {
        let all = Self.entries(20)
        #expect(ReadingPosition(lastSeen: 12).unread(in: all) == 8)
        #expect(ReadingPosition(lastSeen: nil).unread(in: all) == 0)
    }

    @Test func actorNamesAreSpelledForPeople() {
        #expect(LogActor.you.displayName == "Bạn")
        #expect(LogActor.lead.displayName == "AI Lead")
        #expect(LogActor.role(name: "UI").displayName == "UI")
        #expect(LogActor.omni.displayName == "Omni")
    }
}
