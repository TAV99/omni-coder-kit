import Foundation

public enum PaletteGroup: CaseIterable, Sendable {
    case commands, goTo, settings

    public var title: String {
        switch self {
        case .commands: "Lệnh"
        case .goTo: "Đi tới"
        case .settings: "Cài đặt"
        }
    }
}

/// One row of the ⌘K palette.
@MainActor
public struct PaletteItem: Identifiable {
    public let id = UUID()
    public var group: PaletteGroup
    public var title: String
    public var shortcut: String?
    public var perform: () -> Void

    public init(group: PaletteGroup, title: String, shortcut: String? = nil, perform: @escaping () -> Void) {
        self.group = group
        self.title = title
        self.shortcut = shortcut
        self.perform = perform
    }

    /// Case- and diacritic-insensitive, so "thu lai" finds "Thử lại". Order is kept.
    public static func filter(_ items: [PaletteItem], query: String) -> [PaletteItem] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard query.isEmpty == false else { return items }
        return items.filter {
            $0.title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}
