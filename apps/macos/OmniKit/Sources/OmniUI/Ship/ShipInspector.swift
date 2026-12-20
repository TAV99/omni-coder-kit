import AppKit
import OmniCore
import SwiftUI

/// Export a patch or request an independently confirmed local branch from Core.
/// On a real connection both actions fetch fresh patch bytes from Core.
struct ShipInspector: View {
    let model: AppModel
    @State private var method = Method.patch
    @State private var copied = false

    enum Method: Hashable { case patch, copy }

    private var files: [FileChange] {
        if let candidate = model.desktop?.candidate {
            return candidate.decision == .accepted ? candidate.files.map { FileChange(path: $0.path, added: $0.added, removed: $0.removed, diff: $0.diff) } : []
        }
        return model.tasks.filter { $0.state == .accepted }.compactMap(\.draft).flatMap(\.files)
    }

    /// Core's word on exporting (P2). Without it, the older preview rules apply.
    private var canExport: Bool { model.desktop?.ship.map(\.canExport) ?? true }

    var body: some View {
        let integrated = model.desktop?.status == "integrated"
        let ship = model.desktop?.ship
        InspectorPane(title: "Xuất đề xuất", subtitle: integrated ? "Core đã tích hợp" : "\(files.count) tệp đã chấp nhận") {
            if let ship {
                ShipStateLabel(state: ship.state)
                if let tested = ship.testedDigest {
                    LabeledContent("Đã test") { Text(Digest.short(tested)).monospaced() }
                }
                if let digest = ship.digest {
                    LabeledContent("Ứng viên") { Text(Digest.short(digest)).monospaced() }
                }
            }
            if model.desktop?.candidate != nil { ReviewDiffButton(model: model) }
            if integrated {
                Label("Core xác nhận đã tích hợp sau khi bạn duyệt trong terminal.", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(Tone.evidence.text)
            } else {
                Picker("Cách xuất", selection: $method) {
                    Text("Tệp .patch").tag(Method.patch)
                    Text(model.desktop == nil ? "Sao chép diff" : "Sao chép patch").tag(Method.copy)
                }
                .pickerStyle(.radioGroup)
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(files, id: \.path) { file in
                    HStack {
                        Text(file.path).monospaced().lineLimit(1).truncationMode(.head)
                        Spacer()
                        Text("+\(file.added) −\(file.removed)").foregroundStyle(Palette.secondaryText)
                    }
                    .font(.callout)
                }
            }
            if let problem = model.desktop?.problem, model.desktop?.candidate == nil, !integrated {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text)
            }
            Text(model.desktop == nil
                 ? "Patch tạo từ các đề xuất đã chấp nhận. Nếu nhánh của bạn đã đổi, git apply có thể báo xung đột."
                 : "Patch lấy mới từ Core mỗi lần xuất. Xuất hay sao chép không thay đổi repo; tích hợp chỉ xác nhận được trong terminal.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
            if copied {
                Label(ship == nil ? "Đã sao chép patch từ Core." : "Đã sao chép patch. SHA-256 khớp Core.", systemImage: "doc.on.clipboard").font(.callout)
            }
            Divider()
            if model.desktop != nil, model.rust?.client.health.supports("v1.git_status") == true {
                HandoffSteps(ship: ship, git: model.desktop?.git, github: model.desktop?.github,
                             tracking: model.desktop?.tracking, integrated: integrated)
                if let client = model.rust?.client, client.health.supports("v1.git_delivery"),
                   let git = model.desktop?.git, let plan = CoreIPC.LocalDelivery(git) {
                    LocalDeliveryButton(plan: plan, client: client, model: model).id(plan)
                }
                GitHandoffSection(git: model.desktop?.git, problem: model.desktop?.gitProblem,
                                  offersNativeDelivery: model.rust?.client.health.supports("v1.git_delivery") == true && model.desktop?.git.flatMap(CoreIPC.LocalDelivery.init) != nil) {
                    Task { await model.refreshGit() }
                }
            } else {
                Label("Tạo nhánh và commit: chưa hỗ trợ", systemImage: "lock")
                    .foregroundStyle(Palette.secondaryText)
            }
            if let github = model.desktop?.github {
                GitHubReceiptsSection(github: github, tracking: model.desktop?.tracking)
            }
            if let draft = model.desktop?.draft {
                ShipDraftSection(draft: draft)
            }
        } actions: {
            if !integrated {
                Button(method == .patch ? "Xuất patch…" : model.desktop == nil ? "Sao chép diff" : "Sao chép patch", action: export)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(files.isEmpty || !canExport || ((method == .patch || model.store.desktop != nil) && model.canSendCommands == false))
            }
        }
    }

    private func export() {
        copied = false
        switch method {
        case .copy:
            if model.store.desktop != nil {
                Task {
                    guard let patch = await model.acceptedPatch() else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(patch, forType: .string)
                    copied = true
                }
                return
            }
            let diff = files.map { "diff --git a/\($0.path) b/\($0.path)\n\($0.diff)\n" }.joined()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(diff, forType: .string)
        case .patch:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "omni-\(model.run?.id ?? "run").patch"
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                Task { await model.exportPatch(to: url) }
            }
        }
    }
}

/// Core's export state in words. Only "ready" can export.
struct ShipStateLabel: View {
    let state: String

    var body: some View {
        let (word, symbol, tone): (String, String, Tone) = switch state {
        case "ready": ("Sẵn sàng xuất", "checkmark.circle.fill", .evidence)
        case "pending_decision": ("Chờ bạn chọn", "person.fill", .attention)
        case "stale": ("Không còn hợp lệ", "exclamationmark.triangle", .error)
        case "rejected": ("Đã từ chối", "xmark.circle", .neutral)
        case "integrated": ("Đã tích hợp", "checkmark.seal.fill", .evidence)
        case "unavailable": ("Chưa có ứng viên", "minus.circle", .neutral)
        default: (state, "questionmark.circle", .neutral)
        }
        VStack(alignment: .leading, spacing: 2) {
            Label(word, systemImage: symbol).foregroundStyle(tone.text)
            if state == "stale" {
                Text("Tệp gốc, bằng chứng hoặc lựa chọn đã đổi. Cần chạy lại để kiểm mới.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }
}
