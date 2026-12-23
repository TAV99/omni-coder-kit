import OmniCore
import SwiftUI

/// The correction gate for one task: reviewer notes, this task's findings and a note.
/// Selections never cross tasks, and the send is bound to the gate version on screen.
struct CoreCorrectionInspector: View {
    let model: AppModel
    let task: SquadTask
    @State private var selected: Set<String> = []
    @State private var note = ""
    @State private var comments: [InlineFeedback] = []

    /// With a profile, the person's own round ends the corrections whatever its number.
    private var isLastRound: Bool { model.desktop?.executionPolicy?.autonomy?.corrects == true }

    var body: some View {
        let payload = try? InlineFeedback.note(note, comments: comments)
        let desktop = model.desktop
        let gate = desktop?.gate
        let findings = desktop?.correctableFindings(for: task.id) ?? []
        let validation = desktop?.validation ?? Validation()
        InspectorPane(title: "Review chưa đạt: \(task.title)",
                      subtitle: "\(desktop?.reviewer ?? "Reviewer") · \(findings.filter { $0.severity == "must_fix" }.count) phải sửa, \(findings.filter { $0.severity != "must_fix" }.count) gợi ý") {
            if let notes = desktop?.assessment?.notes, !notes.isEmpty {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Nhận xét của reviewer").bold()
                    Text(notes).textSelection(.enabled)
                }
            }
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Gửi lại cho \(task.role)").bold()
                ForEach(findings, id: \.id) { finding in
                    Toggle(isOn: Binding { selected.contains(finding.id) } set: { isOn in
                        if isOn { selected.insert(finding.id) } else { selected.remove(finding.id) }
                    }) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(finding.id) · \(finding.severity == "must_fix" ? "Phải sửa" : "Gợi ý")")
                                .font(.callout)
                                .foregroundStyle(finding.severity == "must_fix" ? Tone.error.text : Palette.secondaryText)
                            Text(finding.title)
                            if finding.taskId != task.id {
                                Text("Reviewer không gắn lỗi này với tác vụ nào").font(.callout).foregroundStyle(Palette.secondaryText)
                            }
                            Text(Finding(id: finding.id, severity: .suggestion, title: "", path: finding.path, line: finding.line).location ?? "Nhận xét chung")
                                .monospaced(finding.path != nil).font(.callout).foregroundStyle(Palette.secondaryText)
                            if !finding.suggestion.isEmpty {
                                Text(finding.suggestion).font(.callout).foregroundStyle(Palette.secondaryText).textSelection(.enabled)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            VStack(alignment: .leading, spacing: Metrics.xs) {
                if desktop?.canReadTaskWorkspaces == true {
                    ReviewDiffButton(model: model, taskID: task.id, comments: $comments)
                }
                ForEach(comments.indices, id: \.self) { index in
                    let chip = comments[index]
                    HStack(alignment: .top) {
                        VStack(alignment: .leading) {
                            Text("#\(chip.seq) · \(chip.path):\(chip.line) (\(chip.side == .old ? "cũ" : "mới"))")
                                .font(.caption.monospaced())
                            Text(verbatim: chip.comment)
                        }
                        Spacer()
                        Button("Bỏ nhận xét", systemImage: "xmark.circle") { comments.remove(at: index) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    .padding(Metrics.sm).background(.quaternary, in: .rect(cornerRadius: Metrics.rowRadius))
                }
                Text("Lời dặn thêm").bold()
                TextField("Không bắt buộc", text: $note, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)
                if let payload, payload.utf8.count > 2048 {
                    Text("Yêu cầu dài \(payload.utf8.count)/2048 byte. Hãy rút gọn lời dặn hoặc bỏ bớt nhận xét.")
                        .font(.callout).foregroundStyle(Tone.error.text)
                }
            }
            if let gate {
                Label("Lần sửa \(gate.version) trên \(validation.correctionLimit). Sau đó Core build, chạy test và review lại; bằng chứng cũ bị bỏ.\(isLastRound ? " Đây là lần sửa cuối: chưa đạt nữa thì run dừng." : "")",
                      systemImage: "clock")
                    .font(.callout)
            }
            if let left = desktop?.graph?.retriesRemaining {
                Text("Lần sửa đồ thị còn lại (khôi phục worker): \(left). Tách biệt với lần sửa review.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            ValidationSummary(validation: validation)
        } actions: {
            Button("Gửi yêu cầu sửa") {
                guard let version = gate?.version else { return }
                let ids = findings.map(\.id).filter(selected.contains)
                guard let text = payload else { return }
                Task { await model.correct(version: version, taskID: task.id, findingIDs: ids, note: text) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(selected.isEmpty || (payload?.utf8.count ?? Int.max) > 2048 || !model.canSendCommands)
        }
        // A new gate or another task starts a fresh selection limited to this task's findings.
        .onChange(of: [model.run?.id ?? "", task.id] + findings.map(\.id) + [String(gate?.version ?? 0)], initial: true) {
            selected = Set(findings.filter { $0.severity == "must_fix" }.map(\.id))
            note = ""
            comments = []
        }
    }
}

/// Build and test evidence for the current attempt, with the suite and both meanings kept apart.
struct ValidationSummary: View {
    let validation: Validation

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text(validation.revalidating ? "Đang kiểm lại sau khi sửa" : "Bằng chứng hiện tại").bold()
            if let test = validation.test {
                Text("Bộ test: \(Text(test).monospaced())").font(.callout)
            }
            step("Build", validation.build, detail: validation.buildDigest.map { "digest build \(Digest.short($0))" })
            step("Test", validation.tests, detail: validation.testedDigest.map { "digest đã test \(Digest.short($0))" })
            if let report = validation.report, validation.tests == .passed {
                // The first line is Core's summary; the rest is raw runner output.
                let lines = report.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                Text(String(lines.first ?? "")).font(.callout).monospaced().textSelection(.enabled).foregroundStyle(Palette.secondaryText)
                if lines.count > 1, !lines[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    DisclosureGroup("Log test") {
                        ScrollView { Text(String(lines[1])).font(.callout).monospaced().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(maxHeight: 160)
                    }
                    .font(.callout)
                }
            }
            if let diagnostic = validation.diagnostic {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chẩn đoán (văn bản từ công cụ, chưa kiểm chứng)").font(.callout).foregroundStyle(Palette.secondaryText)
                    ScrollView { Text(diagnostic).font(.callout).monospaced().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 160)
                }
            }
        }
    }

    private func step(_ title: String, _ state: Validation.Step, detail: String?) -> some View {
        let (word, symbol, tone): (String, String, Tone) = switch state {
        case .pending: ("Chưa chạy", "circle", .neutral)
        case .running: ("Đang chạy", "circle.dotted", .active)
        case .passed: ("Đạt", "checkmark.circle.fill", .evidence)
        case .failed: ("Chưa đạt", "xmark.octagon", .error)
        case .skipped: ("Không áp dụng", "minus.circle", .neutral)
        }
        return HStack(alignment: .firstTextBaseline) {
            Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(tone.mark) }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(word).foregroundStyle(tone.text)
                if let detail { Text(detail).monospaced().foregroundStyle(Palette.secondaryText) }
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

enum Digest {
    static func short(_ digest: String) -> String { String(digest.prefix(12)) }
}
