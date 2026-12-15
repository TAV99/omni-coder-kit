/// The three views of one run, switched from the toolbar.
public enum RunTab: String, CaseIterable, Identifiable, Sendable {
    case tasks
    case activity
    case lead

    public var id: Self { self }

    public var title: String {
        switch self {
        case .tasks: "Tác vụ"
        case .activity: "Hoạt động"
        case .lead: "AI Lead"
        }
    }
}
