import OmniUI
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
}
