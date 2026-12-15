import OmniCore
import SwiftUI

/// The Core link at the bottom of the sidebar.
struct CoreStatusFooter: View {
    let connection: ConnectionState

    var body: some View {
        let status = ConnectionStatus(connection)
        Label {
            Text(status.title).foregroundStyle(status.tone.text)
        } icon: {
            Image(systemName: status.symbol).foregroundStyle(status.tone.mark)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
    }
}
