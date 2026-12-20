/// What the sidebar can show in the main column.
public enum SidebarItem: Hashable, Sendable {
    /// Lead P2: pre-run discovery chat with one CLI Lead.
    case discovery
    case run(String)
    case team
    case extensions
    /// P14: reviewed notes of the open project.
    case memory
    case tools
    case providers
}
