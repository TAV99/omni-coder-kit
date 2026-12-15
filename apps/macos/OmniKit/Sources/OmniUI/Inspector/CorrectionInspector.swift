import OmniCore
import SwiftUI

/// A failed review: pick the findings to send back, add a note, within the two-attempt limit.
struct CorrectionInspector: View {
    let model: AppModel
    let task: SquadTask
    let review: Review
    @State private var draft: CorrectionDraft

    init(model: AppModel, task: SquadTask, review: Review) {
        self.model = model
        self.task = task
        self.review = review
        _draft = State(initialValue: CorrectionDraft(review: review))
    }

    var body: some View {
        InspectorPane(title: "Review chưa đạt: \(task.title)", subtitle: "Reviewer · \(review.mustFix.count) lỗi phải sửa, \(review.findings.count - review.mustFix.count) gợi ý") {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                ForEach(review.findings) { finding in
                    Toggle(isOn: binding(for: finding.id)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(finding.severity == .mustFix ? "Phải sửa" : "Gợi ý")
                                .font(.callout)
                                .foregroundStyle(finding.severity == .mustFix ? Tone.error.text : Palette.secondaryText)
                            Text(finding.title)
                            Text(finding.location ?? "Nhận xét chung").monospaced(finding.location != nil).font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Lời dặn thêm").bold()
                TextField("Ví dụ: giữ nguyên tên hàm cũ", text: $draft.note, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)
            }
            if review.correctionsExhausted {
                Label("Đã dùng hết \(Review.correctionLimit) lần sửa. Omni không tự sửa vòng thứ ba; hãy chấp nhận một phần, từ chối, hoặc chạy lại từ đầu.", systemImage: "hand.raised")
                    .foregroundStyle(Tone.attention.text)
            } else {
                Label("Lần sửa \(draft.attemptNumber) trên \(Review.correctionLimit). Nếu lần \(Review.correctionLimit) vẫn chưa đạt, run dừng và chờ bạn quyết định.", systemImage: "clock")
                    .font(.callout)
                Text("\(task.role) chỉ sửa trong \(task.scope.propose.joined(separator: ", ")) · reviewer chấm lại sau đó")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
        } actions: {
            Button(model.store.desktop == nil ? "Từ chối \(task.id)" : "Hủy run") {
                Task {
                    if model.store.desktop != nil { await model.controlRun(.cancel) }
                    else { await model.reject(taskID: task.id) }
                }
            }
                .disabled(model.canSendCommands == false)
            Button("Gửi yêu cầu sửa") {
                let sent = draft
                Task { await model.sendCorrection(taskID: task.id, findingIDs: sent.review.findings.map(\.id).filter(sent.selected.contains), note: sent.note) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(draft.canSend == false || model.canSendCommands == false)
        }
        .onChange(of: review) { _, newReview in draft = CorrectionDraft(review: newReview) }
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding {
            draft.selected.contains(id)
        } set: { isOn in
            if isOn { draft.selected.insert(id) } else { draft.selected.remove(id) }
        }
    }
}
