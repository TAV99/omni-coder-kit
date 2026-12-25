import OmniCore
import SwiftUI

/// The parts of a hand-over most runs never touch: the schedule, worker questions,
/// the exact text sent, and the single steps the one button otherwise runs together.
struct HandoverOptions: View {
    let workspace: WorkspaceModel
    let session: DiscoverySession
    let snapshot: CoreIPC.DiscoverySnapshot
    @Bindable var form: HandoverForm
    let isIdle: Bool

    @State private var showsGoal = false
    @State private var showsRouting = false

    private var canReviewTeam: Bool {
        isIdle && snapshot.approved && snapshot.runId == nil && !form.preset.isEmpty && !form.order.test.isEmpty
            && workspace.client.workerSupport.isolatedDefault
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.lg) {
            ExecutionPolicySection(
                policy: $form.executionPolicy, mode: .coordinate,
                providers: Runtime.allCases.filter { cli in form.order.team.contains { $0.role == .worker && $0.provider == cli } },
                support: workspace.client.workerSupport, team: form.order.team, workspace: workspace)
            if session.supportsWorkerQuestions {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Worker được hỏi lại khi làm (tối đa 1 câu mỗi lượt)", isOn: $form.workerQuestions)
                    Text("Có thể tốn thêm lượt gọi CLI.").font(.callout).foregroundStyle(Palette.secondaryText)
                }
            }
            FoldRow(title: "Nội dung worker nhận",
                    detail: "\(form.design.sharedGoalBytes)/\(CoreIPC.maxDiscoveryTextBytes) byte", isOpen: $showsGoal,
                    blocked: !form.design.fitsByteLimit)
            if showsGoal {
                Text(form.design.sharedGoal).font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            steps
            if session.supportsProviderRegistry, !form.preset.isEmpty {
                FoldRow(title: "Định tuyến và danh mục CLI", detail: "Đọc tại máy, không gọi CLI", isOpen: $showsRouting)
                if showsRouting { TeamRouting(session: session, form: form, canReview: canReviewTeam) }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!isIdle)
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Làm từng bước").bold()
            HStack(spacing: Metrics.sm) {
                Button("Nhờ Lead soạn lại") { Task { _ = await session.proposeDesign() } }
                    .help("Lead viết lại bản giao việc từ cuộc trò chuyện. Chạy 1 lượt gọi CLI Lead.")
                if let design = snapshot.design, !snapshot.approved {
                    Button("Chỉ duyệt nội dung") {
                        Task { _ = await session.decideDesign(digest: design.digest, decision: .approve) }
                    }
                    .disabled(!form.design.matches(design))
                    .help("Duyệt nội dung mà chưa giao việc, ví dụ để nhờ Lead chọn worker.")
                    Button("Bỏ bản này", role: .destructive) {
                        Task { _ = await session.decideDesign(digest: design.digest, decision: .reject) }
                    }
                }
                if snapshot.approved {
                    Button("Nhờ Lead chọn worker") {
                        let order = form.order
                        Task {
                            _ = await session.proposeTeam(preset: order.preset, test: order.test, workers: nil,
                                                          workerQuestions: order.workerQuestions, executionPolicy: order.executionPolicy,
                                                          lead: order.teamLead)
                        }
                    }
                    .disabled(!canReviewTeam)
                    .help("Lead chọn trong các worker của đội. Chạy 1 lượt gọi CLI Lead.")
                }
            }
            if let assembly = snapshot.assembly, snapshot.approved {
                Text("Lần chọn gần nhất: \(assembly.reason)").font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }
}

/// Passive CLI registry, and choosing workers by preference and required paths. Zero CLI calls.
private struct TeamRouting: View {
    let session: DiscoverySession
    let form: HandoverForm
    let canReview: Bool

    @State private var registry: CoreIPC.ProviderRegistry?
    @State private var problem: String?
    @State private var specialty = "Chính"
    @State private var paths = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let problem { Text(problem).font(.callout).foregroundStyle(Tone.error.text) }
            ForEach(registry?.profiles ?? []) { profile in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(profile.name) · \(DiscoveryText.provider(profile.primary.provider)) · \(ProviderRegistryText.configuredModel(profile.primary))")
                    Text("\(profile.primary.installed ? "Có trên máy" : "Không tìm thấy") · \(ProviderRegistryText.authEvidence(profile.primary)) · \(profile.primary.responses) phản hồi, \(profile.primary.failures) lỗi · \(ProviderRegistryText.quotaSummary(profile.primary))")
                        .foregroundStyle(Palette.secondaryText)
                    if let blocked = ProviderRegistryText.blockedReason(profile.primary.blocked) {
                        Text(blocked).foregroundStyle(Tone.attention.text)
                    }
                }
                .font(.callout)
            }
            if session.supportsTeamRoute {
                HStack(spacing: Metrics.sm) {
                    TextField("Chuyên môn", text: $specialty).frame(maxWidth: 140)
                    TextField("Đường dẫn bắt buộc, cách nhau bằng dấu phẩy", text: $paths)
                    Button("Chọn theo ưu tiên", action: route).disabled(!canReview)
                        .help("Cần duyệt nội dung trước. Chọn worker theo thứ tự trong đội và đường dẫn bắt buộc.")
                }
                .textFieldStyle(.roundedBorder)
            }
        }
        .task(id: form.preset) {
            do {
                registry = try await session.loadProviderRegistry(preset: form.preset)
                problem = nil
            } catch {
                problem = "Không đọc được danh mục CLI."
            }
        }
    }

    private func route() {
        let order = form.order
        let required = paths.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let name = specialty.trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = CoreIPC.TeamRouteRule(specialty: name.isEmpty ? "Chính" : name, prefer: form.teamWorkers.map(\.name),
                                         paths: required.isEmpty ? nil : required)
        Task {
            _ = await session.routeTeam(preset: order.preset, test: order.test, routing: [rule],
                                        workerQuestions: order.workerQuestions, executionPolicy: order.executionPolicy,
                                        lead: order.teamLead)
        }
    }
}
