import OmniCore
import SwiftUI

/// The single reviewed candidate: one row per manifest path, the merged diff and both digests.
/// Accept and reject apply to the whole candidate. Nothing here changes the repository.
struct CandidateInspector: View {
    let model: AppModel
    @State private var selectedPath: String?
    @State private var confirmsReject = false

    var body: some View {
        let desktop = model.desktop
        let candidate = desktop?.candidate
        InspectorPane(title: "Ứng viên đã review", subtitle: subtitle(candidate)) {
            if let candidate {
                ReviewDiffButton(model: model)
                files(candidate)
                if let file = candidate.files.first(where: { $0.path == selectedPath }) {
                    if file.diff.isEmpty {
                        Text("Core không trả diff cho tệp này.").font(.callout).foregroundStyle(Palette.secondaryText)
                    } else {
                        DiffText(diff: file.diff)
                    }
                }
                digests(candidate)
                Text(candidate.decision == .accepted
                     ? "Đã chấp nhận. Xuất patch ở bước Ship. Repo chưa đổi."
                     : "Chấp nhận chọn bản này để xuất patch hoặc tạo nhánh ở bước Ship. Repo chưa đổi.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            } else if desktop?.candidateRejected == true {
                Label("Bạn đã từ chối toàn bộ ứng viên. Không có gì để xuất.", systemImage: "hand.thumbsdown")
            } else if let text = desktop?.textResult {
                Text("Run Live trả văn bản, không có patch.").foregroundStyle(Palette.secondaryText)
                Text(text).textSelection(.enabled)
            } else if let problem = desktop?.problem {
                Label("Bản xem trước không còn hợp lệ", systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text)
                Text(problem).textSelection(.enabled)
                Text("Tệp nguồn, test hoặc đầu vào build đã đổi so với lúc review. Chạy lại run để có ứng viên mới.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            } else {
                Text("Đang đọc ứng viên từ Core…").foregroundStyle(Palette.secondaryText)
            }
        } actions: {
            if let candidate, candidate.decision == .pending {
                Button("Từ chối cả ứng viên") { confirmsReject = true }
                    .disabled(!model.canSendCommands)
                    .confirmationDialog("Từ chối toàn bộ ứng viên?", isPresented: $confirmsReject) {
                        Button("Từ chối", role: .destructive) {
                            Task { await model.decideCandidate(digest: candidate.reviewedDigest, accept: false) }
                        }
                    } message: {
                        Text("Run kết thúc ở trạng thái đã từ chối. Không thể xuất hay tích hợp ứng viên này.")
                    }
                Button("Chấp nhận cả ứng viên") {
                    Task { await model.decideCandidate(digest: candidate.reviewedDigest, accept: true) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canSendCommands)
            }
        }
        .onChange(of: candidate?.files.map(\.path) ?? [], initial: true) { _, paths in
            if selectedPath.map(paths.contains) != true { selectedPath = paths.first }
        }
    }

    private func subtitle(_ candidate: CandidateView?) -> String? {
        guard let candidate else { return nil }
        let added = candidate.files.map(\.added).reduce(0, +)
        let removed = candidate.files.map(\.removed).reduce(0, +)
        return "\(candidate.files.count) tệp · +\(added) −\(removed) · chưa áp dụng"
    }

    private func files(_ candidate: CandidateView) -> some View {
        VStack(spacing: 0) {
            ForEach(candidate.files) { file in
                Button {
                    selectedPath = file.path
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(file.path).monospaced().lineLimit(1).truncationMode(.middle).help(file.path)
                            Spacer()
                            Text("+\(file.added)").foregroundStyle(Tone.evidence.text)
                            Text("−\(file.removed)").foregroundStyle(Tone.error.text)
                        }
                        Text(meta(file)).foregroundStyle(Palette.secondaryText)
                    }
                    .font(.callout)
                    .padding(.vertical, 5)
                    .padding(.horizontal, Metrics.sm)
                    .contentShape(.rect)
                    .background(selectedPath == file.path ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(file.path), \(meta(file)), thêm \(file.added), bớt \(file.removed)")
            }
        }
    }

    private func meta(_ file: CandidateFile) -> String {
        var parts: [String] = []
        if file.created { parts.append("tạo mới") }
        if !file.owners.isEmpty { parts.append(file.owners.joined(separator: " và ")) }
        switch file.method {
        case "three_way": parts.append("gộp ba chiều")
        case "editor": parts.append("gộp bằng agent")
        default: break
        }
        return parts.isEmpty ? "đề xuất" : parts.joined(separator: " · ")
    }

    private func digests(_ candidate: CandidateView) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Metrics.md, verticalSpacing: Metrics.sm) {
            GridRow {
                Text("Đã test").foregroundStyle(Palette.secondaryText)
                VStack(alignment: .leading, spacing: 1) {
                    Text(candidate.testedDigest.map(Digest.short) ?? "không có").monospaced()
                    Text("Bản mà \(candidate.test ?? "bộ test") đã chạy").foregroundStyle(Palette.secondaryText)
                }
            }
            GridRow {
                Text("Đã review").foregroundStyle(Palette.secondaryText)
                VStack(alignment: .leading, spacing: 1) {
                    Text(Digest.short(candidate.reviewedDigest)).monospaced()
                    Text("Ràng buộc run, job, bằng chứng và kết quả review. Khác digest test là bình thường.").foregroundStyle(Palette.secondaryText)
                }
            }
        }
        .font(.callout)
        .textSelection(.enabled)
    }
}
