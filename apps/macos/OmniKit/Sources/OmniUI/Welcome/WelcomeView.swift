import OmniCore
import SwiftUI

/// First launch: what is ready on this Mac, and a safe way to try Omni.
public struct WelcomeView: View {
    let connection: ConnectionState
    let providers: [ProviderStatus]
    let trySample: () -> Void
    let openProject: () -> Void

    public init(connection: ConnectionState, providers: [ProviderStatus], trySample: @escaping () -> Void, openProject: @escaping () -> Void) {
        self.connection = connection
        self.providers = providers
        self.trySample = trySample
        self.openProject = openProject
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.inspectorBlock) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Omni").font(.largeTitle).bold()
                Text("Giao một mục tiêu cho đội agent của bạn. Bạn duyệt kế hoạch, chấp nhận đề xuất và tự Ship.")
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: Metrics.md) {
                    readiness(ConnectionStatus(connection).title, ok: connection == .connected)
                    ForEach(providers, id: \.runtime) { provider in
                        let ok = provider.installed && provider.authenticated
                        readiness("\(provider.runtime.displayName) · \(ok ? "đã xác thực" : provider.installed ? "chưa xác thực" : "chưa cài")", ok: ok)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Metrics.sm)
            }
            Text("Diễn tập cục bộ không gọi model nào. Run thật chỉ gọi các CLI bạn đã xác thực, và báo trước những gì sẽ tốn.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Mở dự án…", action: openProject)
                Spacer()
                Button("Thử với dự án mẫu", action: trySample)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(28)
        .frame(width: 480)
    }

    private func readiness(_ text: String, ok: Bool) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(ok ? Tone.evidence.mark : Tone.attention.mark)
        }
    }
}
