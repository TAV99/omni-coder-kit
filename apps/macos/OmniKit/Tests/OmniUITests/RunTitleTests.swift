@testable import OmniUI
import Testing

@Suite struct RunTitleTests {
    @Test func takesTheFirstClause() {
        #expect(RunTitle.short("Thêm đăng nhập bằng Apple, giữ nguyên đăng nhập bằng email.") == "Thêm đăng nhập bằng Apple")
    }

    @Test func cutsLongClausesAtAWord() {
        let title = RunTitle.short("Tách module giỏ hàng thành gói riêng và viết lại toàn bộ kiểm thử tích hợp")
        #expect(title.hasSuffix("…"))
        #expect(title.count <= 32)
        #expect(title.hasPrefix("Tách module giỏ hàng"))
    }

    @Test func keepsShortGoals() {
        #expect(RunTitle.short("Sửa mã giảm giá") == "Sửa mã giảm giá")
    }

    /// A conversation's name is the person's own message: the window shows what the sidebar shows.
    @Test func keepsAWholeConversationName() {
        #expect(RunTitle.cut("chào, bạn là model nào ?", limit: 48) == "chào, bạn là model nào ?")
        #expect(RunTitle.cut("Tách module giỏ hàng thành gói riêng và viết lại toàn bộ", limit: 32).count <= 32)
    }

    /// Opening or closing the sidebar leaves the chat column, and its line breaks, alone.
    @Test func chatColumnFitsBesideTheSidebar() {
        #expect(Metrics.chatColumn(window: 1024) == 704)
        #expect(Metrics.chatColumn(window: 1440) == Metrics.contentMaxWidth)
        #expect(Metrics.chatColumn(window: 0) == 320)
    }
}
