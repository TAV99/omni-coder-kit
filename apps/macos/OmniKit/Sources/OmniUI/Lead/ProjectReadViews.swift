import OmniCore
import SwiftUI

/// What the Lead read on one turn: one line that opens the list Core recorded.
struct ProjectReadsRow: View {
    let reads: [CoreIPC.ProjectReadRecord]
    let isPending: Bool
    @State private var isOpen = false

    var body: some View {
        if let summary = ProjectReadText.summary(reads) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Button { isOpen.toggle() } label: {
                    HStack(spacing: Metrics.xs) {
                        Text(isPending ? "Đang đọc dự án… \(summary)" : summary)
                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isOpen ? "Đang mở" : "Đang đóng")
                if isOpen {
                    ForEach(Array(reads.enumerated()), id: \.offset) { _, read in
                        Text(ProjectReadText.row(read)).textSelection(.enabled)
                    }
                    .padding(.leading, Metrics.md)
                }
            }
            .font(.callout)
            .foregroundStyle(Palette.secondaryText)
        }
    }
}

extension View {
    /// Asked once per project, before its first message. Either answer sends the message; "Hủy" keeps the draft.
    func readQuestion(isPresented: Binding<Bool>, session: DiscoverySession, send: @escaping () -> Void) -> some View {
        let lead = session.snapshot?.provider ?? session.selectedProvider
        func answer(_ allow: Bool) {
            Task { if await session.setProjectRead(allow) { send() } }
        }
        return alert("Cho Lead đọc tệp của dự án này?", isPresented: isPresented) {
            Button("Cho đọc") { answer(true) }
            Button("Không, chỉ trò chuyện") { answer(false) }
            Button("Hủy", role: .cancel) {}
        } message: {
            Text(ProjectReadText.question(lead: DiscoveryText.provider(lead)))
        }
    }
}

/// Settings › Quyền riêng tư: what may leave this Mac during a conversation.
struct PrivacySettingsView: View {
    let session: DiscoverySession
    @State private var saving = false

    var body: some View {
        Form {
            Section {
                Toggle(ProjectReadText.title, isOn: Binding { session.projectRead?.allowed == true } set: { allow in
                    saving = true
                    Task {
                        await session.setProjectRead(allow)
                        saving = false
                    }
                })
                .disabled(session.projectRead == nil || saving)
                Text("Áp dụng cho mọi cuộc trò chuyện của dự án này. Nội dung tệp được đọc sẽ gửi tới nhà cung cấp của CLI đang làm Lead. Core bỏ qua tệp ẩn, tệp Git đã bỏ qua và tệp có dấu hiệu chứa khóa hay mật khẩu, nhưng không bắt được mọi trường hợp.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
                Text("Tắt sẽ chặn ngay lần đọc kế tiếp. Phần đã gửi đi thì không lấy lại được. Mỗi câu trả lời ghi lại những tệp đã đọc.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
                if let problem = session.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text)
                }
            } header: {
                Text("Trò chuyện với Lead")
            }
        }
        .formStyle(.grouped)
        .task { await session.loadProjectRead() }
    }
}
