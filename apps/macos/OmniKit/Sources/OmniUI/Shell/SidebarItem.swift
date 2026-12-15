/// What the sidebar can show in the main column.
public enum SidebarItem: Hashable, Sendable {
    case run(String)
    case team
    case extensions
    /// P14: reviewed notes of the open project.
    case memory
    case providers
}
