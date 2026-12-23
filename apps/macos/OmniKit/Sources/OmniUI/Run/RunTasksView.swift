import OmniCore
import SwiftUI

/// Main: the goal, the stage line, what needs you, and the squad's tasks in three groups.
struct RunTasksView: View {
    let model: AppModel
    @Binding var selection: String?
    @Binding var layout: TaskLayout
    let openActivity: () -> Void

    var body: some View {
        let groups = TaskGroups(model.tasks)
        List(selection: $selection) {
            Section {
                RunHeader(model: model)
                    .listRowSeparator(.hidden)
                    .selectionDisabled()
                if let banner = ConnectionBannerText(model.store.connection, frozenAt: model.store.frozenAt) {
                    ConnectionBanner(text: banner)
                        .listRowSeparator(.hidden)
                        .selectionDisabled()
                }
                if let attention = model.currentAttention {
                    AttentionBanner(attention: attention)
                        // A new attention is a new row; List would otherwise keep the old one drawn.
                        .id(attention.id)
                        .listRowSeparator(.hidden)
                        .selectionDisabled()
                }
                if let gate = model.desktop?.gate, GateBanner.hasNoTarget(gate, taskIDs: Set(model.tasks.map(\.id))) {
                    VStack(alignment: .leading, spacing: Metrics.xs) {
                        Label(model.desktop?.canAssignFindings == true ? GateBanner.unassigned : GateBanner.stuck, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.attention.text)
                        ForEach(gate.findings ?? [], id: \.id) { Text("\($0.title): \($0.suggestion)").font(.callout).textSelection(.enabled) }
                    }
                    .listRowSeparator(.hidden)
                    .selectionDisabled()
                }
                if let desktop = model.desktop, desktop.status != "running" || desktop.problem != nil {
                    VStack(alignment: .leading, spacing: Metrics.xs) {
                        RunStatusLabel(desktop.status)
                        if let ship = desktop.ship, ship.state == "stale" {
                            ShipStateLabel(state: ship.state)
                        }
                        if let problem = desktop.problem {
                            Text(problem).foregroundStyle(Tone.error.text).textSelection(.enabled)
                        }
                        if desktop.facts.canRetry {
                            Text("Chọn Chạy lại run ở bảng chi tiết. Core không tự chạy lại.").font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                    }
                    .listRowSeparator(.hidden)
                    .selectionDisabled()
                } else if model.tasks.isEmpty {
                    Text("AI Lead đang lập kế hoạch. Chưa agent nào được giao việc.")
                        .foregroundStyle(Palette.secondaryText)
                        .listRowSeparator(.hidden)
                        .selectionDisabled()
                }
            }
            if let graph = model.desktop?.graph, !graph.nodes.isEmpty {
                Picker("Cách xem", selection: $layout) {
                    ForEach(TaskLayout.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowSeparator(.hidden)
                .selectionDisabled()
            }
            if layout == .graph, let graph = model.desktop?.graph, !graph.nodes.isEmpty {
                if let policy = graph.executionPolicy {
                    Section {
                        ExecutionPolicySummary(policy: policy).selectionDisabled().listRowSeparator(.hidden)
                    } header: {
                        RunSectionHeader(title: "Lịch thực thi", detail: "đợt theo thứ tự Core đang chạy")
                    }
                }
                ForEach(Array(graph.waves.enumerated()), id: \.offset) { index, wave in
                    Section {
                        ForEach(wave) { node in
                            GraphNodeRow(node: node, shared: graph.shared).tag(node.id).listRowSeparator(.hidden)
                        }
                    } header: {
                        RunSectionHeader(title: "Đợt \(index + 1)", detail: String(wave.count))
                    }
                }
            } else {
                // A stopped run has nothing moving: its unfinished tasks wait on a retry.
                group(["failed", "interrupted", "cancelled"].contains(model.desktop?.facts.status ?? "") ? "Đã dừng" : "Đang làm", groups.working)
                group("Đang chờ", groups.waiting)
                group("Xong", groups.done)
            }
            if let desktop = model.desktop, desktop.validation.test != nil,
               desktop.validation.revalidating || desktop.validation.build != .pending || desktop.validation.tests != .pending {
                Section {
                    ValidationSummary(validation: desktop.validation).selectionDisabled()
                } header: {
                    RunSectionHeader(title: "Build và test", detail: desktop.validation.revalidating && desktop.validation.correctionsUsed > 0 ? "kiểm lại sau lần sửa \(desktop.validation.correctionsUsed)" : nil)
                }
            }
            if let desktop = model.desktop, !desktop.recovery.isEmpty || desktop.graph?.exhausted.isEmpty == false {
                Section {
                    ForEach(desktop.recovery) { RecoveryStepRow(step: $0).selectionDisabled() }
                } header: {
                    RunSectionHeader(title: "Khôi phục", detail: recoveryDetail(desktop.graph))
                }
            }
            if let desktop = model.desktop, let roles = desktop.roles, roles.lead != nil || roles.reviewer != nil {
                Section {
                    if let lead = roles.lead {
                        RoleRouteRow(title: "Lead", route: lead, original: desktop.facts.team.first { $0.name == lead.name })
                            .selectionDisabled()
                    }
                    if let reviewer = roles.reviewer {
                        RoleRouteRow(title: "Reviewer", route: reviewer, original: desktop.facts.team.first { $0.name == reviewer.name })
                            .selectionDisabled()
                    }
                    if let manifest = desktop.skillManifest, !manifest.isEmpty {
                        ForEach(manifest.keys.sorted(), id: \.self) { agent in
                            SkillManifestRow(agent: agent, skills: manifest[agent] ?? [:]).selectionDisabled()
                        }
                    }
                } header: {
                    RunSectionHeader(title: "Lead và reviewer", detail: "CLI đang dùng trong run này")
                } footer: {
                    if desktop.skillManifest?.isEmpty == false {
                        Text("Skill đã nạp trước lượt đầu tiên. Không chứng minh model đã đọc.")
                            .font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                }
            }
        }
        .listStyle(.inset)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let thread = model.conversation {
                ChatComposer(model: model, thread: thread)
            } else {
                LeadComposer(model: model)
            }
        }
    }

    private func recoveryDetail(_ graph: GraphSummary?) -> String? {
        guard let graph else { return nil }
        let exhausted = graph.exhausted.isEmpty ? nil : "hết hạn mức: \(graph.exhausted.map(\.displayName).joined(separator: ", "))"
        let budget = graph.retriesRemaining.map { "còn \($0) lần sửa đồ thị" }
        let joined = [budget, exhausted].compactMap(\.self).joined(separator: " · ")
        return joined.isEmpty ? nil : joined
    }

    @ViewBuilder
    private func group(_ title: String, _ tasks: [SquadTask]) -> some View {
        if tasks.isEmpty == false {
            Section {
                ForEach(tasks) { task in
                    TaskRow(task: task, log: model.recentLog(role: task.role), openFullLog: openActivity)
                        .tag(task.id)
                        // As in the artboard: rows sit on the section rule, without rules between them.
                        .listRowSeparator(.hidden)
                }
            } header: {
                Text("\(Text(title).bold().foregroundStyle(.primary))  \(Text(String(tasks.count)).foregroundStyle(Palette.secondaryText))")
            }
        }
    }
}

/// Goal, a line about when it started, and the stage line.
struct RunHeader: View {
    let model: AppModel

    var body: some View {
        if let run = model.run {
            VStack(alignment: .leading, spacing: Metrics.md) {
                Text(run.goal)
                    .font(.title2).bold()
                    .fixedSize(horizontal: false, vertical: true)
                Text(headerLine(run))
                    .foregroundStyle(Palette.secondaryText)
                StageLine(current: run.stage)
            }
            .padding(.vertical, Metrics.sm)
        }
    }

    /// Run ID, parent and raw phase stay visible even though the stage line groups build and test.
    private func headerLine(_ run: Run) -> String {
        let started = "Bắt đầu \(run.startedAt.formatted(date: .omitted, time: .shortened))"
        guard let facts = model.desktop?.facts else {
            return "\(started) · kế hoạch v\(run.planVersion) · \(run.mode == .real ? "run thật" : "diễn tập")"
        }
        var parts = ["#\(run.id)", started, facts.mode.title, "pha \(facts.phase)"]
        if let plan = model.desktop?.plan { parts.append("kế hoạch v\(plan.version)") }
        if let test = facts.test { parts.append("test \(test)") }
        if let parent = facts.parent { parts.append("chạy lại từ #\(parent)") }
        return parts.joined(separator: " · ")
    }
}
