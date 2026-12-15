import Foundation
import OmniCore
import SwiftUI

extension EnvironmentValues {
    /// Set while Core is not connected: statuses on screen are as of this time.
    @Entry var frozenAt: Date?
    /// False while Core is reconnecting or offline; commands are disabled with a reason.
    @Entry var coreAcceptsCommands = true
}

/// Words for the connection banner, or nil while connected.
struct ConnectionBannerText: Equatable {
    var title: String
    var detail: String

    init?(_ state: ConnectionState, frozenAt: Date?) {
        let time = frozenAt.map { $0.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) } ?? "trước đó"
        switch state {
        case .connected:
            return nil
        case .reconnecting(let attempt, _):
            title = "Mất kết nối Omni Core · đang kết nối lại (lần \(attempt))"
        case .offline:
            title = "Mất kết nối Omni Core"
        }
        detail = "Đây là bản lưu lúc \(time) và có thể đã cũ. Agent vẫn chạy trong Core nếu Core còn sống."
    }
}

/// The banner shown above the task list while Core is not connected.
struct ConnectionBanner: View {
    let text: ConnectionBannerText

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.lg) {
            Image(systemName: "bolt.horizontal.circle").foregroundStyle(.red).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(text.title).bold()
                Text(text.detail).foregroundStyle(Palette.secondaryText)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, Metrics.lg)
        .padding(.horizontal, Metrics.xl)
        .background(.quinary, in: .rect(cornerRadius: Metrics.attentionRadius))
        .accessibilityElement(children: .combine)
    }
}
