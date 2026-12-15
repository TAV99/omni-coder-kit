import OmniCore
import SwiftUI

/// One structural request in the Lead thread (P13), from the person or the Lead. Decisions exist
/// only while Core's live gate is this run, request and version; the app never applies a graph.
struct ReplanRequestView: View {
    let model: AppModel
    let view: CoreIPC.ReplanView
    let lead: String
    var newRun: () -> Void = {}
    @State private var reviewing = false

    private var author: String {
        model.desktop?.replanAuthors[view.requestId] == "Human" ? "Bạn" : lead
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(author) đề xuất đổi cấu trúc đồ thị · \(Text(view.requestId).monospaced())").bold()
                Spacer()
                Label(ReplanCard.title(view, live: ReplanCard.live(view, model: model)), systemImage: ReplanCard.symbol(view))
                    .font(.callout)
                    .foregroundStyle(ReplanCard.tone(view, live: ReplanCard.live(view, model: model)).text)
            }
            if let reason = view.reason, view.state != "expired" {
                Text(reason).textSelection(.enabled)
            }
            Text(ReplanCard.summary(view)).font(.callout).foregroundStyle(Palette.secondaryText)
            if view.state == "expired", let reason = ReplanText.expiry(view.reason) {
                Text(reason).font(.callout).foregroundStyle(Palette.secondaryText)
            }
            if view.state == "queued" {
                Text("Core giữ chỗ cho đề xuất này. Lead lập đề xuất khi các tác vụ đang chạy xong; bạn sẽ xem trước khi có gì thay đổi.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            if view.before != nil {
                HStack {
                    Spacer()
                    Button(ReplanCard.live(view, model: model) ? "Xem thay đổi và quyết định…" : "Xem thay đổi…") { reviewing = true }
                        .keyboardShortcut(ReplanCard.live(view, model: model) ? .defaultAction : nil)
                }
            }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .background(Palette.secondaryText.opacity(0.08), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Đề xuất đổi cấu trúc \(view.requestId) của \(author), \(ReplanCard.title(view, live: ReplanCard.live(view, model: model)))")
        .sheet(isPresented: $reviewing) {
            ReplanReviewSheet(model: model, requestID: view.requestId, newRun: {
                reviewing = false
                newRun()
            })
        }
    }
}

enum ReplanCard {
    /// A matching pending live gate, run, request and version.
    @MainActor static func live(_ view: CoreIPC.ReplanView, model: AppModel) -> Bool {
        guard let gate = model.desktop?.gate, gate.isReplan, view.state == "pending",
              String(view.id) == model.run?.id else { return false }
        return gate.requestId == view.requestId && gate.version == view.version
    }

    static func title(_ view: CoreIPC.ReplanView, live: Bool) -> String {
        if live { return view.requiresNewRun == true ? "Cần run mới · chỉ có thể từ chối" : "Đang chờ bạn quyết định" }
        if view.state == "pending" { return "Đang chờ" }
        return ReplanText.state(view.state).capitalizedFirst
    }

    static func symbol(_ view: CoreIPC.ReplanView) -> String {
        switch view.state {
        case "applied": "checkmark.circle"
        case "rejected": "xmark.circle"
        case "expired": "clock.badge.xmark"
        case "queued": "clock"
        default: "arrow.triangle.branch"
        }
    }

    static func tone(_ view: CoreIPC.ReplanView, live: Bool) -> Tone {
        switch view.state {
        case "applied": .evidence
        case "pending": live ? .attention : .neutral
        default: .neutral
        }
    }

    /// Counts only: the private request text never reaches the app.
    static func summary(_ view: CoreIPC.ReplanView) -> String {
        var parts: [String] = []
        if let from = view.baseGraphVersion ?? view.version {
            parts.append(view.proposedGraphVersion.map { "đồ thị v\(from) → v\($0)" } ?? "dựa trên đồ thị v\(from)")
        }
        let removed = view.removed
        if !removed.isEmpty { parts.append("thay \(removed.joined(separator: ", "))") }
        if let added = view.added, !added.isEmpty { parts.append("thêm \(added.joined(separator: ", "))") }
        if let changed = view.changed, !changed.isEmpty { parts.append("đổi \(changed.joined(separator: ", "))") }
        if let retained = view.retained, !retained.isEmpty { parts.append("giữ checkpoint \(retained.joined(separator: ", "))") }
        if view.requiresNewRun == true { parts.append("cần quyền, vai trò hay test mới") }
        return parts.isEmpty ? "Chưa có bản xem trước." : parts.joined(separator: " · ")
    }
}

/// The frozen preview: a keyboard-navigable diff list or a wave graph, then the decision.
struct ReplanReviewSheet: View {
    let model: AppModel
    let requestID: String
    var newRun: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var layout = TaskLayout.list
    @State private var submitting = false

    private var view: CoreIPC.ReplanView? { model.desktop?.replans.first { $0.requestId == requestID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let view {
                header(view)
                Divider()
                Group {
                    if layout == .list { ReplanDiffList(view: view) } else { ReplanGraph(view: view) }
                }
                .frame(minHeight: 320)
                Divider()
                footer(view)
            } else {
                ContentUnavailableView("Không còn đề xuất \(requestID)", systemImage: "arrow.triangle.branch")
                    .frame(minHeight: 200)
                HStack { Spacer(); Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction) }.padding(Metrics.lg)
            }
        }
        .frame(minWidth: 620, idealWidth: 720, minHeight: 480)
    }

    private func header(_ view: CoreIPC.ReplanView) -> some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text("Đổi cấu trúc \(view.requestId)").font(.title3.bold())
                Spacer()
                Picker("Cách xem", selection: $layout) {
                    ForEach(TaskLayout.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if let reason = view.reason { Text(reason).textSelection(.enabled) }
            Text(ReplanCard.summary(view)).font(.callout).foregroundStyle(Palette.secondaryText)
        }
        .padding(Metrics.lg)
    }

    @ViewBuilder
    private func footer(_ view: CoreIPC.ReplanView) -> some View {
        let live = ReplanCard.live(view, model: model)
        let pending = model.desktop?.pendingReplanDecision.flatMap {
            $0.requestId == view.requestId && $0.version == view.version ? $0 : nil
        }
        let paused = model.desktop?.status != "running"
        let decidable = live && pending == nil && !submitting && model.canSendCommands && !paused
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let pending {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                    Label(pending.problem ?? "Đang gửi quyết định…",
                          systemImage: pending.problem == nil ? "arrow.up.circle" : "questionmark.circle")
                        .foregroundStyle((pending.problem == nil ? Tone.active : Tone.attention).text)
                    Spacer()
                    if pending.problem != nil, let decision = pending.decision {
                        Button("Bỏ lần gửi này") { Task { await model.discardPendingReplan(proposal: false) } }
                        Button(decision == .accept ? "Gửi lại: chấp nhận" : "Gửi lại: từ chối") { decide(view, decision) }
                            .disabled(submitting || !model.canSendCommands)
                    }
                }
            } else {
                Text(note(view, live: live, paused: paused))
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // No default button for a decision: the person must choose one explicitly.
            HStack(spacing: Metrics.md) {
                Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if view.requiresNewRun == true {
                    Button("Tạo run mới riêng…", action: newRun)
                        .help("Mở bảng run mới. Bạn tự xem lại đội, quyền và test trước khi gửi.")
                }
                if live || pending != nil {
                    Button("Từ chối") { decide(view, .reject) }.disabled(!decidable)
                    if view.applicable {
                        Button("Chấp nhận v\(view.proposedGraphVersion ?? 0)") { decide(view, .accept) }.disabled(!decidable)
                    }
                }
            }
        }
        .font(.callout)
        .padding(Metrics.lg)
    }

    private func note(_ view: CoreIPC.ReplanView, live: Bool, paused: Bool) -> String {
        if live && paused { return "Run đang tạm dừng. Tiếp tục run rồi quyết định." }
        if live && view.requiresNewRun == true {
            return "Đề xuất này cần quyền, vai trò, công cụ hay test mới nên không áp dụng được trong run này. Từ chối để Lead tiếp tục với đồ thị hiện tại; nếu cần, tạo một run mới riêng."
        }
        if live {
            return "Chấp nhận thì Core thay đồ thị: tác vụ đã xong giữ nguyên checkpoint, các tác vụ bị thay hoặc làm lại chạy ở đợt sau. Quyền và tệp được phép không đổi. Reviewer và test vẫn chạy như cũ."
        }
        return "Bản xem trước đã chốt. \(ReplanText.state(view.state).capitalizedFirst)."
    }

    private func decide(_ view: CoreIPC.ReplanView, _ decision: CoreIPC.ReplanDecision) {
        guard let version = view.version else { return }
        submitting = true
        Task {
            await model.decideReplan(requestID: view.requestId, version: version, decision: decision)
            submitting = false
        }
    }
}

/// Every difference as one row: task changes, replacements, edges, executors, checkpoints and waves.
struct ReplanDiffList: View {
    let view: CoreIPC.ReplanView

    var body: some View {
        List {
            Section("Tác vụ") {
                ForEach(rows, id: \.id) { row in
                    ReplanTaskRow(row: row)
                }
            }
            if !replacements.isEmpty {
                Section("Thay thế") {
                    ForEach(replacements, id: \.0) { old, new in
                        Text("\(Text(old).monospaced()) → \(Text(new.joined(separator: ", ")).monospaced())")
                            .accessibilityLabel("\(old) được thay bằng \(new.joined(separator: ", "))")
                    }
                }
            }
            Section("Phụ thuộc") {
                ForEach(edgeRows, id: \.0) { text, tag in
                    HStack {
                        Text(text).monospaced()
                        Spacer()
                        if let tag { Text(tag).foregroundStyle(Palette.secondaryText) }
                    }
                    .accessibilityElement(children: .combine)
                }
                if edgeRows.isEmpty { Text("Không có phụ thuộc.").foregroundStyle(Palette.secondaryText) }
            }
            if !executorRows.isEmpty {
                Section("Worker chạy thay") {
                    ForEach(executorRows, id: \.self) { Text($0) }
                }
            }
            Section("Checkpoint giữ lại") {
                Text((view.retained ?? []).isEmpty ? "Chưa có tác vụ nào xong." : (view.retained ?? []).joined(separator: ", "))
                    .monospaced(!(view.retained ?? []).isEmpty)
            }
            if let waves = view.remainingWaves, !waves.isEmpty {
                Section("Các đợt còn lại") {
                    ForEach(Array(waves.enumerated()), id: \.offset) { index, wave in
                        Text("Đợt \(index + 1): \(Text(wave.joined(separator: ", ")).monospaced())")
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    struct Row {
        let id: String
        let kind: String
        let owner: String
        let task: String?
        let writes: [String]
        let dependsBefore, dependsAfter: [String]?
    }

    private var rows: [Row] {
        let before = Dictionary((view.before ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let after = view.tasks ?? []
        let removed = Set(view.removed)
        let added = Set(view.added ?? []), changed = Set(view.changed ?? [])
        let invalid = Set(view.invalidated ?? []), retained = Set(view.retained ?? [])
        func kind(_ id: String) -> String {
            if removed.contains(id) { return "Bị thay" }
            if added.contains(id) { return "Thêm" }
            if changed.contains(id) { return "Đổi" }
            if invalid.contains(id) { return "Làm lại" }
            if retained.contains(id) { return "Giữ checkpoint" }
            return "Không đổi"
        }
        var result = (view.before ?? []).map { task in
            let next = after.first { $0.id == task.id }
            return Row(id: task.id, kind: kind(task.id), owner: (next ?? task).worker, task: (next ?? task).task,
                       writes: (next ?? task).writes, dependsBefore: task.dependsOn, dependsAfter: next?.dependsOn)
        }
        for task in after where before[task.id] == nil {
            result.append(Row(id: task.id, kind: kind(task.id), owner: task.worker, task: task.task,
                              writes: task.writes, dependsBefore: nil, dependsAfter: task.dependsOn))
        }
        return result
    }

    private var replacements: [(String, [String])] {
        view.removed.compactMap { old in view.replaced?[old].map { (old, $0) } }
    }

    private var edgeRows: [(String, String?)] {
        let before = Set((view.beforeEdges ?? []).map { "\($0.from) → \($0.to)" })
        guard let afterEdges = view.afterEdges else { return before.sorted().map { ($0, nil) } }
        let after = Set(afterEdges.map { "\($0.from) → \($0.to)" })
        return before.union(after).sorted().map { edge in
            (edge, before.contains(edge) && after.contains(edge) ? nil : after.contains(edge) ? "mới" : "bỏ")
        }
    }

    private var executorRows: [String] {
        let before = view.beforeExecutorOverrides ?? [:], after = view.executorOverrides ?? before
        return Set(before.keys).union(after.keys).sorted().compactMap { id in
            switch (before[id], after[id]) {
            case let (old?, new?) where old == new: "\(id): \(new)"
            case let (old?, new?): "\(id): \(old) → \(new)"
            case let (nil, new?): "\(id): \(new) (mới)"
            case let (old?, nil): "\(id): bỏ \(old)"
            default: nil
            }
        }
    }
}

struct ReplanTaskRow: View {
    let row: ReplanDiffList.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Text(row.id).monospaced())  \(Text(row.task ?? "").fontWeight(.medium))").lineLimit(2)
                Spacer()
                Text(row.kind).foregroundStyle(tone.text)
            }
            Text(detail).font(.callout).foregroundStyle(Palette.secondaryText)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var tone: Tone {
        switch row.kind {
        case "Thêm", "Đổi": .active
        case "Bị thay", "Làm lại": .attention
        case "Giữ checkpoint": .evidence
        default: .neutral
        }
    }

    private var detail: String {
        var parts = ["Phụ trách: \(row.owner)"]
        if !row.writes.isEmpty { parts.append("ghi \(row.writes.joined(separator: ", "))") }
        let before = row.dependsBefore.map { $0.isEmpty ? "không" : $0.joined(separator: ", ") }
        let after = row.dependsAfter.map { $0.isEmpty ? "không" : $0.joined(separator: ", ") }
        switch (before, after) {
        case let (b?, a?) where b != a: parts.append("chờ \(b) → \(a)")
        case let (_, a?) where a != "không": parts.append("chờ \(a)")
        case let (b?, nil) where b != "không": parts.append("từng chờ \(b)")
        default: break
        }
        return parts.joined(separator: " · ")
    }
}

/// Before and after side by side, by wave. Each node is a focusable element with its dependencies.
struct ReplanGraph: View {
    let view: CoreIPC.ReplanView

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            HStack(alignment: .top, spacing: Metrics.xl) {
                column("Trước · v\(view.baseGraphVersion ?? view.version ?? 1)", tasks: view.before ?? [], waves: nil)
                if let after = view.tasks {
                    column("Sau · v\(view.proposedGraphVersion ?? 0)", tasks: after, waves: view.remainingWaves)
                } else {
                    VStack(alignment: .leading) {
                        Text("Sau").bold()
                        Text(view.requiresNewRun == true ? "Không có đồ thị mới trong run này." : "Chưa có đồ thị mới.")
                            .foregroundStyle(Palette.secondaryText)
                    }
                }
            }
            .padding(Metrics.lg)
        }
    }

    private func column(_ title: String, tasks: [CoreIPC.Assignment], waves: [[String]]?) -> some View {
        let layers = Self.layers(tasks, remaining: waves, retained: view.retained ?? [])
        return VStack(alignment: .leading, spacing: Metrics.md) {
            Text(title).bold()
            ForEach(Array(layers.enumerated()), id: \.offset) { index, layer in
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text(index == 0 && waves != nil && !(view.retained ?? []).isEmpty ? "Đã xong" : "Đợt \(index + (waves != nil && !(view.retained ?? []).isEmpty ? 0 : 1))")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                    HStack(alignment: .top, spacing: Metrics.sm) {
                        ForEach(layer, id: \.id) { task in node(task) }
                    }
                }
            }
        }
        .frame(minWidth: 240, alignment: .leading)
    }

    private func node(_ task: CoreIPC.Assignment) -> some View {
        let tone: Tone = (view.retained ?? []).contains(task.id) ? .evidence
            : (view.added ?? []).contains(task.id) || (view.changed ?? []).contains(task.id) ? .active
            : view.replaced?[task.id] != nil ? .attention : .neutral
        return VStack(alignment: .leading, spacing: 2) {
            Text(task.id).monospaced().bold().foregroundStyle(tone.text)
            Text(task.worker).font(.callout)
            if !task.dependsOn.isEmpty {
                Text("← \(task.dependsOn.joined(separator: ", "))").font(.callout).monospaced().foregroundStyle(Palette.secondaryText)
            }
        }
        .padding(Metrics.sm)
        .frame(minWidth: 90, alignment: .leading)
        .background(tone.mark.opacity(0.1), in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tone.mark.opacity(0.4)))
        .focusable()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(task.id), \(task.worker), \(task.task)"
            + (task.dependsOn.isEmpty ? "" : ", chờ \(task.dependsOn.joined(separator: ", "))"))
        .help(task.task)
    }

    /// Core's remaining waves when given, with retained checkpoints first; otherwise dependency depth.
    static func layers(_ tasks: [CoreIPC.Assignment], remaining: [[String]]?, retained: [String]) -> [[CoreIPC.Assignment]] {
        let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if let remaining {
            let done = retained.compactMap { byID[$0] }
            let rest = remaining.map { $0.compactMap { byID[$0] } }.filter { !$0.isEmpty }
            return (done.isEmpty ? [] : [done]) + rest
        }
        var depth: [String: Int] = [:]
        func level(_ id: String, _ seen: Set<String> = []) -> Int {
            if let known = depth[id] { return known }
            guard let task = byID[id], !seen.contains(id) else { return 0 }
            let value = (task.dependsOn.map { level($0, seen.union([id])) + 1 }.max() ?? 0)
            depth[id] = value
            return value
        }
        let maxDepth = tasks.map { level($0.id) }.max() ?? -1
        return maxDepth < 0 ? [] : (0...maxDepth).map { d in tasks.filter { depth[$0.id] == d } }.filter { !$0.isEmpty }
    }
}

/// The explicit structural request action, next to ordinary chat. Text goes only to Core's private journal.
struct ReplanComposer: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var sending = false

    private var pending: PendingReplanCommand? { model.desktop?.pendingReplanProposal }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text("Đề xuất đổi cấu trúc kế hoạch").font(.title3.bold())
            Text("Mô tả việc muốn tách, gộp hay thay các tác vụ chưa xong. Lead lập đề xuất khi đợt hiện tại xong; Core cho bạn xem trước và chỉ đổi đồ thị khi bạn chấp nhận. Quyền, tệp được phép, reviewer và test không đổi. Còn \(remaining) lần đổi trong run này.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Palette.secondaryText.opacity(0.3)))
                .disabled(pending != nil)
                .accessibilityLabel("Nội dung đề xuất đổi cấu trúc")
            HStack {
                if let problem = pending?.problem {
                    Label(problem, systemImage: "questionmark.circle").foregroundStyle(Tone.attention.text)
                } else if text.utf8.count > CoreIPC.maxReplanText * 3 / 4 {
                    Text("\(text.utf8.count)/\(CoreIPC.maxReplanText) byte").monospacedDigit()
                        .foregroundStyle(text.utf8.count > CoreIPC.maxReplanText ? Tone.error.text : Palette.secondaryText)
                }
                Spacer()
            }
            .font(.callout)
            HStack(spacing: Metrics.md) {
                Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let pending, pending.problem != nil {
                    Button("Bỏ đề xuất này") { Task { await model.discardPendingReplan(proposal: true) } }
                    Button("Gửi lại") { send(pending.text ?? "") }.disabled(sending || !model.canSendCommands)
                } else {
                    Button("Gửi đề xuất") { send(text) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(sending || pending != nil || !model.canSendCommands || model.desktop?.canProposeReplan != true
                                  || !RustCoreClient.fitsReplanText(text))
                }
            }
        }
        .padding(Metrics.xl)
        .frame(width: 520)
        .onAppear { if let saved = pending?.text { text = saved } }
    }

    private var remaining: Int {
        max(0, CoreIPC.maxStructuralChanges + 1 - (model.desktop?.graph?.graphVersion ?? 1))
    }

    private func send(_ value: String) {
        sending = true
        Task {
            if await model.proposeReplan(value) { dismiss() }
            sending = false
        }
    }
}

/// The explicit "change the plan's structure" action above the chat composer.
struct ReplanAction: View {
    let model: AppModel
    @State private var composing = false

    private var pending: PendingReplanCommand? { model.desktop?.pendingReplanProposal }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Text(hint).font(.callout).foregroundStyle(pending?.problem == nil ? Palette.secondaryText : Tone.attention.text)
            Spacer()
            Button(pending?.problem != nil ? "Xem đề xuất chưa rõ…" : "Đề xuất đổi cấu trúc…", systemImage: "arrow.triangle.branch") {
                composing = true
            }
            .disabled(!(model.desktop?.canProposeReplan == true || pending != nil) || !model.canSendCommands)
            .help("Tách, gộp hay thay tác vụ chưa xong. Khác với tin nhắn thường và đổi chỉ dẫn một tác vụ.")
        }
        .sheet(isPresented: $composing) { ReplanComposer(model: model) }
    }

    private var hint: String {
        if let problem = pending?.problem { return problem }
        if pending != nil { return "Đang gửi đề xuất đổi cấu trúc…" }
        if model.desktop?.canProposeReplan == true { return "Có thể đề xuất đổi cấu trúc đồ thị lúc này." }
        if (model.desktop?.graph?.graphVersion ?? 1) > CoreIPC.maxStructuralChanges { return "Run này đã dùng hết hai lần đổi cấu trúc." }
        return "Đề xuất đổi cấu trúc mở lại giữa các đợt, khi không có cổng hay yêu cầu nào đang chờ."
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
