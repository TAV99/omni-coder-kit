import OmniCore
import SwiftUI

/// What each CLI can do on this Mac. Credentials stay with the CLI; quota is shown only when known.
public struct ProvidersView: View {
    @Bindable var config: ConfigModel

    public init(config: ConfigModel) {
        self.config = config
    }

    public var body: some View {
        Form {
            ForEach(config.providers, id: \.runtime) { provider in
                Section(provider.runtime.displayName) {
                    LabeledContent("Cài đặt") { check(provider.installed, yes: "Đã cài", no: "Chưa cài") }
                    LabeledContent("Xác thực") { check(provider.authenticated, yes: "Đã xác thực qua CLI", no: "Chưa xác thực") }
                    LabeledContent("Model") {
                        check(provider.modelsAvailable == provider.modelsTotal,
                              yes: "\(provider.modelsAvailable) trên \(provider.modelsTotal) dùng được",
                              no: "\(provider.modelsAvailable) trên \(provider.modelsTotal) dùng được")
                    }
                    LabeledContent("Hạn mức", value: provider.quota.title)
                    Toggle(isOn: Binding {
                        config.paidAPI[provider.runtime] ?? false
                    } set: {
                        config.paidAPI[provider.runtime] = $0
                    }) {
                        Text("Cho phép API trả phí")
                        Text("Tắt: Omni chỉ dùng gói thuê bao của CLI. Bật: mỗi lần gọi API được báo trước chi phí.")
                    }
                }
            }
            Section {
                Text("Thông tin đăng nhập do từng CLI giữ. Omni không đọc, không lưu và không hiển thị chúng.")
                    .foregroundStyle(Palette.secondaryText)
            }
        }
        .formStyle(.grouped)
    }

    private func check(_ ok: Bool, yes: String, no: String) -> some View {
        Label(ok ? yes : no, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(ok ? Tone.evidence.text : Tone.attention.text)
    }
}

extension Quota {
    var title: String {
        switch self {
        case .unknown: "không rõ"
        case .known(let remaining): "còn \(remaining)"
        }
    }
}
