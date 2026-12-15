import SwiftUI

/// Message to the AI Lead. It waits for the Lead's next turn; it never redirects a running one.
struct LeadComposer: View {
    let model: AppModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: Metrics.md) {
                Text("AI Lead").font(.callout).foregroundStyle(Palette.secondaryText)
                TextField("Nhắn cho lượt tiếp theo (⌘L)", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onSubmit(send)
                Button("Gửi", action: send)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || text.utf8.count > 2048 || model.canSendCommands == false)
            }
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.vertical, Metrics.xl)
            if model.store.desktop?.chatOpen == false {
                Text("Hộp thư Lead đã đóng: run đã kết thúc hoặc đã gửi đủ 32 tin.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Metrics.contentPadding)
                    .padding(.bottom, Metrics.md)
            }
        }
        .disabled(model.store.desktop?.chatOpen == false || !model.canSendCommands)
        .background(.bar)
        .focusedSceneValue(\.focusLead, FocusLeadAction { isFocused = true })
    }

    private func send() {
        let message = text.trimmingCharacters(in: .whitespaces)
        guard message.isEmpty == false else { return }
        text = ""
        Task { await model.sendLeadMessage(message) }
    }
}
