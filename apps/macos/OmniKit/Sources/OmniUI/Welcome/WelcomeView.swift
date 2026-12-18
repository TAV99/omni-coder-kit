import OmniCore
import SwiftUI

/// First launch: what is ready on this Mac, a CLI Lead picker for pre-run discovery,
/// and a safe way to try Omni.
public struct WelcomeView: View {
    let connection: ConnectionState
    let providers: [ProviderStatus]
    let trySample: () -> Void
    let openProject: () -> Void
    let openDiscovery: ((Runtime) -> Void)?
    @State private var selectedLead: Runtime

    public init(connection: ConnectionState, providers: [ProviderStatus], trySample: @escaping () -> Void,
                openProject: @escaping () -> Void, openDiscovery: ((Runtime) -> Void)? = nil) {
        self.connection = connection
        self.providers = providers
        self.trySample = trySample
        self.openProject = openProject
        self.openDiscovery = openDiscovery
        _selectedLead = State(initialValue: Self.defaultLead(from: providers))
    }

    /// Picks the first authenticated CLI provider, or Codex CLI when none is verified yet.
    public static func defaultLead(from providers: [ProviderStatus]) -> Runtime {
        providers.first(where: { $0.installed && $0.authenticated })?.runtime
            ?? providers.first(where: \.installed)?.runtime
            ?? .codex
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.inspectorBlock) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Omni").font(.largeTitle).bold()
                Text("Trao đổi mục tiêu với một CLI Lead, duyệt thiết kế và kế hoạch, chấp nhận đề xuất rồi tự Ship.")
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
            GroupBox {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Picker("CLI Lead mặc định", selection: $selectedLead) {
                        ForEach(Runtime.allCases, id: \.self) { runtime in
                            Text(runtime.displayName).tag(runtime)
                        }
                    }
                    .accessibilityLabel("Chọn CLI Lead để trao đổi trước khi tạo run")
                    Text("Mở thư mục dự án để làm rõ mục tiêu với một CLI Lead trước khi chọn đội, preset hay test. Mở và đọc hội thoại không gọi CLI; chỉ gửi tin mới tốn lượt CLI.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Metrics.sm)
            }
            Text("Diễn tập cục bộ không gọi model nào. Run thật chỉ gọi các CLI bạn đã xác thực, và báo trước những gì sẽ tốn.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Mở dự án…") {
                    if let openDiscovery {
                        openDiscovery(selectedLead)
                    } else {
                        openProject()
                    }
                }
                Spacer()
                Button("Thử với dự án mẫu", action: trySample)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(28)
        .frame(width: 500)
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
