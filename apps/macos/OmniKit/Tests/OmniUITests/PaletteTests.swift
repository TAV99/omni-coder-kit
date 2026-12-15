import Testing
@testable import OmniUI

@MainActor
struct PaletteTests {
    static let items = [
        PaletteItem(group: .commands, title: "Thử lại T2", perform: {}),
        PaletteItem(group: .commands, title: "Duyệt kế hoạch", perform: {}),
        PaletteItem(group: .goTo, title: "Hoạt động", perform: {}),
        PaletteItem(group: .settings, title: "Nhà cung cấp", perform: {}),
    ]

    @Test func emptyQueryKeepsEverythingInOrder() {
        #expect(PaletteItem.filter(Self.items, query: "").map(\.title) == Self.items.map(\.title))
    }

    @Test func matchesWithoutVietnameseMarks() {
        #expect(PaletteItem.filter(Self.items, query: "thu lai").map(\.title) == ["Thử lại T2"])
        #expect(PaletteItem.filter(Self.items, query: "NHA CUNG").map(\.title) == ["Nhà cung cấp"])
    }

    @Test func groupsHaveVietnameseTitles() {
        #expect(PaletteGroup.allCases.map(\.title) == ["Lệnh", "Đi tới", "Cài đặt"])
    }
}
