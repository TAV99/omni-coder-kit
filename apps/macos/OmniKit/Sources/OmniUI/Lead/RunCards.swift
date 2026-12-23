import OmniCore
import SwiftUI

/// The end of a run's part of the conversation: one line of progress, or the one thing to decide.
/// Every button sends the same request, bound to the same version or digest, as the run page.
struct RunMomentView: View {
    static let id = "run-moment"

    let model: AppModel
    let workspace: WorkspaceModel?
    let moment: RunMoment
    /// Opens the run page with every task, log and form.
    let openDetails: () -> Void

    var body: some View {
        Group {
            switch moment {
            case .planning, .working, .asking: RunProgressRow(model: model, isWaiting: moment == .asking, openDetails: openDetails)
            case .plan: PlanCard(model: model)
            case .correction: CorrectionCard(model: model)
            case .recovery(let id):
                if let gate = model.desktop?.gate, let task = id.flatMap({ model.store.tasks[$0] }) {
                    CoreRecoveryInspector(model: model, task: task, gate: gate)
                }
            case .steering:
                if let gate = model.desktop?.gate { SteeringInspector(model: model, gate: gate) }
            case .result, .accepted, .rejected: ResultCard(model: model, moment: moment, openDetails: openDetails)
            case .stopped: StoppedCard(model: model, workspace: workspace, openDetails: openDetails)
            }
        }
        .environment(\.isChatCard, true)
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
    }
}

/// Who is working and how far the run is, in one line.
private struct RunProgressRow: View {
    let model: AppModel
    let isWaiting: Bool
    let openDetails: () -> Void

    var body: some View {
        if let run = model.run, let desktop = model.desktop {
            let isMoving = !isWaiting && desktop.status != "paused"
            HStack(spacing: Metrics.sm) {
                if isMoving { ProgressView().controlSize(.small) }
                Text(isWaiting ? "Chờ bạn trả lời ở trên" : RunProgressText.line(
                    status: desktop.status, stage: run.stage, tasks: model.tasks, validation: desktop.validation, reviewer: desktop.reviewer))
                    .foregroundStyle(isWaiting ? Tone.attention.text : Palette.secondaryText)
                Button("Xem tác vụ", action: openDetails).buttonStyle(.link)
            }
            .font(.callout)
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: Plan

/// What approving starts: who does what, in which files, in which order, and who checks it.
struct PlanCard: View {
    let model: AppModel
    @State private var showsMore = false

    var body: some View {
        if let plan = model.desktop?.plan {
            VStack(alignment: .leading, spacing: Metrics.lg) {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                    Text("Kế hoạch").font(.headline)
                    Text("v\(plan.version)").font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if let previous = plan.previousVersion {
                    let changes = PlanChangeSummary.make(plan)
                    Text(changes.isEmpty ? "Không đổi tác vụ nào so với v\(previous)."
                         : "So với v\(previous): " + changes.map { "\($0.word.lowercased()) \($0.id)" }.joined(separator: ", ") + ".")
                        .font(.callout)
                }
                PlanTaskList(plan: plan, team: model.desktop?.facts.team ?? [])
                Divider()
                facts(plan)
                FoldRow(title: "Chi tiết thực thi", detail: "Lịch chạy, hạn mức, công cụ và ghi chú", isOpen: $showsMore)
                if showsMore {
                    VStack(alignment: .leading, spacing: Metrics.lg) {
                        if let policy = model.planPolicy { ExecutionPolicySummary(policy: policy) }
                        QuotaSection(model: model)
                        LocalToolsSection(model: model)
                        ContextBudgetSection(budget: model.desktop?.contextBudget, selected: model.desktop?.leadNotes ?? [],
                                             newRun: { model.newRunRequested = true })
                    }
                    .padding(.leading, Metrics.contentPadding / 2)
                }
                Divider()
                HStack(spacing: Metrics.md) {
                    Button("Duyệt và bắt đầu") { Task { await model.approvePlan(version: plan.version) } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!model.canApprovePlan)
                    PlanChangeButton(model: model, version: plan.version, title: "Yêu cầu sửa…")
                        .controlSize(.large)
                    Text("Đội chỉ bắt đầu sau khi bạn duyệt. Dự án của bạn chưa đổi.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
            .chatCard("Kế hoạch v\(plan.version)")
        }
    }

    @ViewBuilder
    private func facts(_ plan: PlanProposal) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            if let reviewer = plan.reviewer ?? model.desktop?.reviewer {
                Label("\(reviewer) kiểm toàn bộ kết quả trước khi tới bạn", systemImage: "checkmark.shield")
            } else {
                Label("Đội chưa có reviewer nên chưa duyệt được. Thêm reviewer trong Cài đặt › Đội.", systemImage: "xmark.shield")
                    .foregroundStyle(Tone.error.text)
            }
            if let test = model.desktop?.facts.test {
                Label("Test: \(Text(test).monospaced())", systemImage: "checklist")
            }
            if let autonomy = model.planPolicy?.autonomy {
                Label("\(AutonomyText.title): \(AutonomyText.name(autonomy))", systemImage: "shield")
                    .help(AutonomyText.always)
            }
            if model.planPolicy?.isRepresentable == false {
                Label("Kế hoạch có thiết lập mà bản app này chưa hiển thị được. Cập nhật app để duyệt.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Tone.attention.text)
            }
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
    }
}

/// The tasks of a plan in their order. Waves are named only when there is more than one.
struct PlanTaskList: View {
    let plan: PlanProposal
    let team: [CoreIPC.Agent]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            ForEach(Array(plan.waves.enumerated()), id: \.offset) { index, wave in
                if plan.waves.count > 1 {
                    Text(index == 0 ? "Đợt 1" : "Đợt \(index + 1), sau đợt \(index)")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
                ForEach(wave, id: \.id) { task in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.task).fixedSize(horizontal: false, vertical: true)
                        Text(owner(task.worker))
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                        Text("\(Text("Ghi").foregroundStyle(Palette.secondaryText))  \(Text(task.writes.isEmpty ? "không tệp nào" : task.writes.joined(separator: ", ")).monospaced())")
                            .font(.callout)
                    }
                    .textSelection(.enabled)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func owner(_ name: String) -> String {
        guard let agent = team.first(where: { $0.name == name }) else { return name }
        return "\(name) · \(agent.provider.displayName) · quyền \(agent.permission.title)"
    }
}

/// The plan after the decision, folded to one line above the work it started.
struct ApprovedPlanRow: View {
    let model: AppModel
    let plan: PlanProposal
    @State private var isOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            FoldRow(title: "Kế hoạch v\(plan.version)", detail: "Đã duyệt · \(plan.tasks.count) tác vụ", isOpen: $isOpen)
            if isOpen {
                PlanTaskList(plan: plan, team: model.desktop?.facts.team ?? []).padding(.leading, Metrics.contentPadding / 2)
            }
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
    }
}

/// Asks the Lead for another version of exactly the plan on screen. It never approves anything.
struct PlanChangeButton: View {
    let model: AppModel
    let version: Int?
    let title: String
    @State private var isAsking = false
    @State private var note = ""

    var body: some View {
        Button(title) { isAsking = true }
            .disabled(!model.canSendCommands)
            .popover(isPresented: $isAsking, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: Metrics.md) {
                    Text("Lead sẽ sửa gì?").bold()
                    TextField("Ví dụ: tách phần UI thành hai việc", text: $note, axis: .vertical)
                        .lineLimit(3...6)
                        .frame(width: 280)
                    HStack {
                        Spacer()
                        Button("Hủy", role: .cancel) { isAsking = false }
                        Button("Gửi cho Lead", action: send)
                            .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || note.utf8.count > 2048)
                    }
                }
                .padding()
            }
    }

    private func send() {
        let text = note
        note = ""
        isAsking = false
        Task {
            if let version { await model.requestPlanChange(version: version, note: text) }
            else { await model.requestPlanChange(note: text) }
        }
    }
}

extension AppModel {
    var planPolicy: CoreIPC.ExecutionPolicy? { desktop?.plan?.executionPolicy ?? desktop?.executionPolicy }

    /// A team needs a reviewer, and a policy this build cannot show must not be approved from it.
    var canApprovePlan: Bool {
        let hasReviewer = desktop?.reviewer != nil || tasks.contains { $0.role == "Reviewer" }
        return hasReviewer && canSendCommands && (planPolicy?.isRepresentable ?? true)
    }
}

// MARK: Corrections

/// The reviewer's findings, sent to one task at a time.
private struct CorrectionCard: View {
    let model: AppModel
    @State private var choice: String?

    var body: some View {
        let tasks = model.tasks.filter { model.desktop?.correctableFindings(for: $0.id).isEmpty == false }
        VStack(alignment: .leading, spacing: Metrics.md) {
            if tasks.count > 1 {
                // The card below names the task in full; a menu as wide as its longest title would not fit.
                Picker("Gửi cho tác vụ", selection: Binding { choice ?? tasks[0].id } set: { choice = $0 }) {
                    ForEach(tasks) { Text("\(RunTitle.short($0.title, limit: 28)) · \($0.role)").tag($0.id) }
                }
                .frame(minWidth: 0, maxWidth: 420, alignment: .leading)
            }
            if let task = tasks.first(where: { $0.id == choice }) ?? tasks.first {
                CoreCorrectionInspector(model: model, task: task)
            } else {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Label(GateBanner.stuck, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.attention.text)
                    ForEach(model.desktop?.gate?.findings ?? [], id: \.id) {
                        Text("\($0.title): \($0.suggestion)").font(.callout).textSelection(.enabled)
                    }
                }
                .chatCard("Review chưa đạt")
            }
        }
    }
}

// MARK: Result

/// The reviewed candidate: what changed, what was checked, and the last decision.
private struct ResultCard: View {
    let model: AppModel
    let moment: RunMoment
    let openDetails: () -> Void
    @State private var openPath: String?
    @State private var confirmsReject = false

    private var candidate: CandidateView? { model.desktop?.candidate }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.lg) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if let candidate { Text(CandidateText.summary(candidate)).font(.callout).foregroundStyle(Palette.secondaryText) }
            }
            if let text = model.desktop?.textResult {
                Text(text).textSelection(.enabled)
            } else if let candidate {
                files(candidate)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(EvidenceChain(model.store).checks, id: \.title) { EvidenceRow(item: $0) }
                }
                ReviewDiffButton(model: model)
            } else if moment != .rejected, let problem = model.desktop?.problem {
                Label("Bản xem trước không còn hợp lệ", systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text)
                Text(problem).textSelection(.enabled)
            } else if moment == .result {
                ProgressView("Đang đọc kết quả…").controlSize(.small)
            }
            Divider()
            footer
        }
        .chatCard(title)
    }

    private var title: String {
        switch moment {
        case .accepted: model.desktop?.status == "integrated" ? "Đã đưa vào dự án" : "Đã chấp nhận"
        case .rejected: "Đã từ chối kết quả"
        default: "Kết quả"
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let candidate, candidate.decision == .pending {
            HStack(spacing: Metrics.md) {
                Button("Chấp nhận") { Task { await model.decideCandidate(digest: candidate.reviewedDigest, accept: true) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canSendCommands)
                Button("Từ chối…") { confirmsReject = true }
                    .disabled(!model.canSendCommands)
                    .confirmationDialog("Từ chối toàn bộ kết quả?", isPresented: $confirmsReject) {
                        Button("Từ chối", role: .destructive) {
                            Task { await model.decideCandidate(digest: candidate.reviewedDigest, accept: false) }
                        }
                    } message: {
                        Text("Run kết thúc ở trạng thái đã từ chối. Không thể xuất hay đưa kết quả này vào dự án.")
                    }
                Text("Chấp nhận chọn bản này cho bước đưa vào dự án. Dự án của bạn chưa đổi.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            .controlSize(.large)
        } else if moment == .accepted, model.desktop?.status != "integrated" {
            HStack(spacing: Metrics.md) {
                Button("Đưa vào dự án…", action: openDetails).controlSize(.large)
                Text("Dự án của bạn chưa đổi.").font(.callout).foregroundStyle(Palette.secondaryText)
            }
        } else {
            Button("Xem chi tiết", action: openDetails).buttonStyle(.link)
        }
    }

    private func files(_ candidate: CandidateView) -> some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            ForEach(candidate.files) { file in
                Button { openPath = openPath == file.path ? nil : file.path } label: {
                    HStack(spacing: Metrics.sm) {
                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                            .rotationEffect(.degrees(openPath == file.path ? 90 : 0))
                            .foregroundStyle(Palette.secondaryText)
                            .accessibilityHidden(true)
                        Text(file.path).monospaced().lineLimit(1).truncationMode(.middle).help(file.path)
                        if file.created { Text("mới").foregroundStyle(Palette.secondaryText) }
                        Text("+\(file.added)").foregroundStyle(Tone.evidence.text)
                        Text("−\(file.removed)").foregroundStyle(Tone.error.text)
                        Spacer(minLength: 0)
                    }
                    .font(.callout)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(file.path), thêm \(file.added), bớt \(file.removed)")
                .accessibilityValue(openPath == file.path ? "Đang mở" : "Đang đóng")
                if openPath == file.path {
                    if file.diff.isEmpty {
                        Text("Core không trả diff cho tệp này.").font(.callout).foregroundStyle(Palette.secondaryText)
                    } else {
                        DiffText(diff: file.diff)
                    }
                }
            }
        }
    }
}

enum CandidateText {
    static func summary(_ candidate: CandidateView) -> String {
        let added = candidate.files.map(\.added).reduce(0, +), removed = candidate.files.map(\.removed).reduce(0, +)
        return "\(candidate.files.count) tệp · +\(added) −\(removed)"
    }
}

// MARK: Stopped

/// A run that ended early. The plain retry is one button; anything with a choice shows the full form.
private struct StoppedCard: View {
    let model: AppModel
    let workspace: WorkspaceModel?
    let openDetails: () -> Void

    /// A refused limit, a policy Core no longer takes or a saved session needs more than "again".
    private var needsChoice: Bool {
        guard let desktop = model.desktop else { return false }
        return desktop.endedOnPolicyRefusal || !desktop.retryKeepsPolicy
            || ["available", "recovered"].contains(desktop.sessionRecovery?.state ?? "")
    }

    var body: some View {
        if needsChoice {
            RunRetryInspector(model: model, workspace: workspace)
        } else if let desktop = model.desktop {
            VStack(alignment: .leading, spacing: Metrics.lg) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(desktop.status == "cancelled" ? "Đã hủy" : "Run dừng vì lỗi").font(.headline)
                    if let problem = desktop.problem {
                        Text(problem).foregroundStyle(Palette.secondaryText).textSelection(.enabled)
                    }
                }
                HStack(spacing: Metrics.md) {
                    Button("Chạy lại") { Task { await workspace?.retryRun(shareHandoff: false) } }
                        .controlSize(.large)
                        .disabled(workspace == nil || !model.canSendCommands)
                    Button("Xem chi tiết", action: openDetails).buttonStyle(.link)
                    Text("Tạo run mới cùng nội dung và đội. Lead lập lại kế hoạch và chờ bạn duyệt.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
            .chatCard("Run đã dừng")
        }
    }
}
