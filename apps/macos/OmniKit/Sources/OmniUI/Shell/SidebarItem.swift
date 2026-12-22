/// What the sidebar can show in the main column.
public enum SidebarItem: Hashable, Sendable {
    /// A conversation that starts with its first message.
    case newChat
    /// An open conversation with a CLI Lead.
    case thread(Int64)
    case run(String)
    // Settings of the sample preview. A real project keeps them in the settings window.
    case team
    case extensions
    case providers
}
