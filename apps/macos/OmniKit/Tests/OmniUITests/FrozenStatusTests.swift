import Foundation
import OmniCore
import Testing
@testable import OmniUI

struct FrozenStatusTests {
    @Test func frozenRunningStatusShowsTheSnapshotTimeAndStopsLooking() {
        let at = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 9, minute: 31))!
        let status = TaskStatus(.running(step: "draft"), frozenAt: at)
        #expect(status.title == "Đang viết · lúc 09:31")
        #expect(status.symbol == "pause.circle")
        #expect(status.tone == .neutral)
    }

    @Test func liveStatusIsUnchanged() {
        #expect(TaskStatus(.running(step: "draft"), frozenAt: nil) == TaskStatus(.running(step: "draft")))
    }

    @Test func connectionBannerExplainsTheSnapshot() {
        let at = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 9, minute: 31))!
        let banner = ConnectionBannerText(.reconnecting(attempt: 3, snapshotAt: at), frozenAt: at)
        #expect(banner?.title == "Mất kết nối Omni Core · đang kết nối lại (lần 3)")
        #expect(banner?.detail == "Đây là bản lưu lúc 09:31 và có thể đã cũ. Agent vẫn chạy trong Core nếu Core còn sống.")
        #expect(ConnectionBannerText(.connected, frozenAt: nil) == nil)
    }
}
