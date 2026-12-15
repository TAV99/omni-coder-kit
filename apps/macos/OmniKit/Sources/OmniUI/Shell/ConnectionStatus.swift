import OmniCore

/// The Core link as an icon, a word and a tone for the sidebar footer.
public struct ConnectionStatus: Equatable, Sendable {
    public var title: String
    public var symbol: String
    public var tone: Tone

    public init(_ state: ConnectionState) {
        switch state {
        case .connected:
            (title, symbol, tone) = ("Core đã kết nối", "checkmark.circle", .evidence)
        case .reconnecting(let attempt, _):
            (title, symbol, tone) = ("Đang kết nối lại · lần \(attempt)", "arrow.triangle.2.circlepath", .neutral)
        case .offline:
            (title, symbol, tone) = ("Mất kết nối với Core", "bolt.horizontal.circle", .error)
        }
    }
}
