import OmniCore
import SwiftUI

/// Lead P3: team selection, optional execution policy, authoritative roster preview, and atomic
/// handoff to a linked interactive coordinate run (`v1.team_propose` & `v1.design_start_plan`).
struct TeamReviewView: View {
    let workspace: WorkspaceModel
    @Bindable var session: DiscoverySession
    let snapshot: CoreIPC.DiscoverySnapshot
    let canSendCommands: Bool
    var onRunStarted: (Int64) -> Void = { _ in }
    /// Opens the team settings with a new preset whose Lead keeps this thread's CLI and model.
    /// With a preset name, opens that preset; without, a new one.
    var openTeam: (CoreIPC.LeadRequirement, String?) -> Void = { _, _ in }

    @Environment(\.appearsActive) private var appearsActive
    @State private var selectedPreset: String = ""
    @State private var presetTeam: [CoreIPC.Agent] = []
    @State private var loadingPreset = false
    @State private var testPath: String = "test.js"
    @State private var selectedWorkers: Set<String> = []
    @State private var executionPolicy: CoreIPC.ExecutionPolicy?
    @State private var workerQuestions = false
    @State private var registry: CoreIPC.ProviderRegistry?
    @State private var registryError: String?
    @State private var loadingRegistry = false
    @State private var routeSpecialty = "Chính"
    @State private var routePaths = ""
    @State private var routeOrder: [String] = []
    @State private var isStartingPlan = false
    @State private var showsAdvanced = false

    private var availableWorkers: [CoreIPC.Agent] {
        presetTeam.filter { $0.role == .worker }
    }

    private var workerProviders: [Runtime] {
        let selected = availableWorkers.filter { selectedWorkers.contains($0.name) }
        let source = selected.isEmpty ? availableWorkers : selected
        return Runtime.allCases.filter { rt in source.contains { $0.provider == rt } }
    }

    /// The preset members a preview would include, for pin coverage before Core resolves the team.
    private var selectedTeam: [CoreIPC.Agent] {
        let names = selectedWorkers.isEmpty ? Set(availableWorkers.map(\.name)) : selectedWorkers
        return presetTeam.filter { $0.role != .worker || names.contains($0.name) }
    }

    private var orderedSelectedWorkers: [String] {
        availableWorkers.map(\.name).filter { selectedWorkers.contains($0) }
    }

    private var trimmedTest: String {
        testPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True if any local control differs from Core's authoritative `snapshot.assembly`.
    private var isPreviewStale: Bool {
        guard let assembly = snapshot.assembly else { return true }
        if assembly.preset != selectedPreset || assembly.test != trimmedTest { return true }
        if (assembly.workerQuestions ?? false) != workerQuestions { return true }
        let assemblyWorkers = Set(assembly.team.filter { $0.role == .worker }.map(\.name))
        if !selectedWorkers.isEmpty && assemblyWorkers != selectedWorkers { return true }
        // Core returns its normalized form (defaults filled); every field, pins included, must match.
        switch (executionPolicy, assembly.executionPolicy) {
        case (nil, nil): return false
        case (let local?, let remote?): return !local.matchesReview(remote)
        default: return true
        }
    }

    /// Core refuses a preset without this Lead; say so before the tester sends anything.
    private var presetMissesLead: Bool {
        !presetTeam.isEmpty && !presetTeam.contains { $0.keeps(snapshot.leadRequirement) }
    }

    /// Core refuses a develop team without a fitting editor; say why before the tester previews.
    private var developIssue: String? {
        presetTeam.isEmpty ? nil : DiscoveryText.developIssue(team: selectedTeam, test: trimmedTest)
    }

    /// Core refuses a model or effort that left its CLI's catalog; name the agent before the preview.
    private var catalogProblem: String? {
        presetTeam.isEmpty ? nil
            : selectedTeam.lazy.compactMap { CoreIPC.ModelOption.problem($0, catalogs: workspace.catalogs) }.first
    }

    private var canPropose: Bool {
        workspace.client.workerSupport.isolatedDefault && session.canAssembleTeam && canSendCommands && !selectedPreset.isEmpty && !trimmedTest.isEmpty
            && !presetMissesLead && developIssue == nil && catalogProblem == nil
    }

    private var canStartPlan: Bool {
        session.canStartPlan && canSendCommands && !isStartingPlan && !isPreviewStale && snapshot.assembly != nil
            && assemblyPolicyIssues.isEmpty
    }

    /// Core's returned assembly, checked with its own team: pins must cover every editor and replacement.
    private var assemblyPolicyIssues: [String] {
        guard let assembly = snapshot.assembly, let policy = assembly.executionPolicy else { return [] }
        return workspace.client.workerSupport.issues(policy, team: assembly.team)
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: Metrics.md) {
                if !workspace.client.workerSupport.isolatedDefault {
                    Label("Cập nhật Core để tạo đội dùng worker cô lập.", systemImage: "exclamationmark.triangle")
                }
                if let runID = snapshot.runId {
                    linkedRunBanner(runID)
                }

                if let outstanding = session.outstanding, isTeamOutstanding(outstanding.payload) {
                    teamOutstandingBar(outstanding)
                }

                if !snapshot.approved {
                    Text("Cần duyệt thiết kế ở bước trên trước khi chọn preset, đội worker và yêu cầu Lead lập kế hoạch.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                } else {
                    configurationControls
                    if let assembly = snapshot.assembly {
                        Divider()
                        assemblyPreview(assembly)
                    }
                }
            }
            .padding(Metrics.sm)
        } label: {
            Label("Chọn đội & yêu cầu lập kế hoạch", systemImage: "person.3.sequence")
        }
        .task(id: workspace.teams) {
            await chooseTeam()
        }
        .onChange(of: snapshot.assembly?.digest) { _, _ in
            syncFromAssembly()
        }
        .onAppear {
            syncFromAssembly()
        }
        // Teams are edited in the settings window. Coming back reads the saved one again.
        .onChange(of: appearsActive) { _, active in
            guard active, snapshot.approved, snapshot.runId == nil else { return }
            Task {
                await chooseTeam()
                await loadPreset(selectedPreset)
            }
        }
    }

    private func linkedRunBanner(_ runID: Int64) -> some View {
        HStack(spacing: Metrics.md) {
            Label("Hội thoại này đã gắn với Run #\(runID). Worker vẫn chờ bạn duyệt kế hoạch trong run đó.",
                  systemImage: "link.circle.fill")
                .foregroundStyle(Tone.evidence.text)
                .font(.callout.bold())
            Spacer()
            Button("Mở Run #\(runID)") {
                Task {
                    await workspace.open(run: runID)
                    onRunStarted(runID)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(Metrics.sm)
        .background(Tone.evidence.mark.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
    }

    private func teamOutstandingBar(_ outstanding: DiscoveryOutstanding) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Label(
                outstanding.problem ?? "Đang gửi yêu cầu tới Core…",
                systemImage: outstanding.problem == nil ? "arrow.up.circle" : "questionmark.circle"
            )
            .foregroundStyle((outstanding.problem == nil ? Tone.active : Tone.attention).text)
            Spacer()
            if outstanding.problem != nil {
                Button("Làm mới") { Task { _ = await session.refresh() } }
                    .disabled(session.isSending || !canSendCommands)
                Button("Bỏ yêu cầu chưa rõ") { session.discardOutstanding() }
                if case .designStartPlan = outstanding.payload {
                    Button("Khôi phục biên nhận tạo kế hoạch") {
                        Task {
                            isStartingPlan = true
                            defer { isStartingPlan = false }
                            if let runID = await workspace.retryDiscoveryStartPlan() {
                                onRunStarted(runID)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isSending || isStartingPlan || !canSendCommands)
                } else {
                    Button("Gửi lại đúng nội dung cũ") { Task { _ = await session.retryOutstanding() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.isSending || !canSendCommands)
                }
            }
        }
        .font(.callout)
        .padding(Metrics.sm)
        .background(Tone.attention.mark.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
    }

    private var configurationControls: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(spacing: Metrics.md) {
                if workspace.teams.isEmpty {
                    Text("Chưa có đội nào. Tạo một đội để giao việc.")
                        .font(.callout)
                        .foregroundStyle(Tone.attention.text)
                    Button("Tạo đội…") { openTeam(snapshot.leadRequirement, nil) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Picker("Preset đội", selection: $selectedPreset) {
                        ForEach(workspace.teams, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .onChange(of: selectedPreset) { _, name in
                        Task { await loadPreset(name) }
                    }
                }
                Button("Tải lại preset") {
                    Task {
                        await workspace.reload()
                        if !selectedPreset.isEmpty { await loadPreset(selectedPreset) }
                    }
                }
                .disabled(!canSendCommands || loadingPreset)
            }

            if presetMissesLead {
                HStack(spacing: Metrics.md) {
                    Label("Preset “\(selectedPreset)” chưa có Lead phù hợp. "
                          + DiscoveryText.leadRequirement(snapshot.leadRequirement),
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(Tone.attention.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Tạo preset mới") { openTeam(snapshot.leadRequirement, nil) }
                }
            } else {
                Text(DiscoveryText.leadRequirement(snapshot.leadRequirement))
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText)
            }

            if !availableWorkers.isEmpty {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Chọn worker cục bộ (1–4 worker từ preset)").font(.callout).bold()
                    ForEach(availableWorkers, id: \.name) { worker in
                        Toggle(isOn: workerBinding(worker.name)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(worker.name) · \(DiscoveryText.agentLine(worker))")
                                Text(DesignReviewText.grantsSummary(for: worker))
                                    .font(.caption)
                                    .foregroundStyle(Palette.secondaryText)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }

            if let catalogProblem, !presetMissesLead {
                HStack(spacing: Metrics.md) {
                    Label(catalogProblem, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(Tone.attention.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Sửa preset “\(selectedPreset)”") { openTeam(snapshot.leadRequirement, selectedPreset) }
                }
            }

            if let developIssue, !presetMissesLead {
                HStack(spacing: Metrics.md) {
                    Label(developIssue, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(Tone.attention.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Sửa preset “\(selectedPreset)”") { openTeam(snapshot.leadRequirement, selectedPreset) }
                }
            }

            DisclosureGroup(isExpanded: $showsAdvanced) {
                advancedOptions.padding(.top, Metrics.sm)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tùy chọn nâng cao").font(.callout).bold()
                    Text(advancedSummary)
                        .font(.caption)
                        .foregroundStyle(trimmedTest.isEmpty ? Tone.attention.text : Palette.secondaryText)
                }
            }
            .onChange(of: trimmedTest.isEmpty) { _, empty in if empty { showsAdvanced = true } }

            // Step 1 of 2. Until a current preview exists this is the way forward, so it leads.
            Text(needsPreview
                 ? "Bước 1/2: bấm Xem trước đội. Core kiểm tra đội ngay trên máy (không gọi CLI), rồi nút Yêu cầu Lead lập kế hoạch hiện bên dưới."
                 : "Bước 2/2: xem lại đội bên dưới rồi bấm Yêu cầu Lead lập kế hoạch.")
                .font(.callout)
                .foregroundStyle(needsPreview ? Color.primary : Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Metrics.sm) {
                previewButton
                Button("Nhờ Lead gợi ý đội") {
                    Task {
                        _ = await session.proposeTeam(
                            preset: selectedPreset,
                            test: trimmedTest,
                            workers: nil,
                            workerQuestions: workerQuestions,
                            executionPolicy: executionPolicy
                        )
                    }
                }
                .disabled(!canPropose)
                .help("Chạy 1 lượt CLI Lead để chọn tập con worker từ preset (không tự chạy khi duyệt thiết kế).")

                // Routing rules live in the advanced options; preview by them only when those are open.
                if session.supportsTeamRoute && !availableWorkers.isEmpty && showsAdvanced {
                    Button("Xem trước theo định tuyến ưu tiên") {
                        let prefer = routeOrder.isEmpty ? orderedSelectedWorkers : routeOrder
                        let parsedPaths = routePaths
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        let rule = CoreIPC.TeamRouteRule(
                            specialty: routeSpecialty.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Chính" : routeSpecialty,
                            prefer: prefer.isEmpty ? availableWorkers.map(\.name) : prefer,
                            paths: parsedPaths.isEmpty ? nil : parsedPaths
                        )
                        Task {
                            _ = await session.routeTeam(
                                preset: selectedPreset,
                                test: trimmedTest,
                                routing: [rule],
                                workerQuestions: workerQuestions,
                                executionPolicy: executionPolicy
                            )
                        }
                    }
                    .disabled(!canPropose)
                    .help("Chọn worker cục bộ theo thứ tự ưu tiên và đường dẫn bắt buộc từ preset hiện có (0 lượt gọi CLI, không tạo quyền mới).")
                }
            }

            Text("Đổi quyền tệp hoặc skill pin cần lưu lại preset ở Cài đặt › Đội rồi xem trước lại. Đổi cấu hình bất kỳ sẽ yêu cầu xem trước lại trước khi lập kế hoạch.")
                .font(.caption)
                .foregroundStyle(Palette.secondaryText)
        }
        .disabled(snapshot.runId != nil || !session.canAssembleTeam || !canSendCommands)
    }

    /// Test file, execution schedule, worker questions and routing: most runs keep the defaults.
    private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(spacing: Metrics.md) {
                Text("Tệp test tương đối").font(.callout).bold()
                TextField("Ví dụ: test.js", text: $testPath)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
            }

            ExecutionPolicySection(
                policy: $executionPolicy,
                mode: .coordinate,
                providers: workerProviders,
                support: workspace.client.workerSupport,
                team: selectedTeam,
                workspace: workspace
            )

            if workspace.client.supportsWorkerQuestions {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Toggle("Cho phép worker hỏi làm rõ khi thực thi (tối đa 1 câu/lượt)", isOn: $workerQuestions)
                        .toggleStyle(.checkbox)
                    Text("Tắt mặc định. Câu hỏi làm rõ của worker được ghi vào mã băm đội và tách biệt hoàn toàn với câu hỏi lập kế hoạch (P8). Có thể tốn thêm lượt gọi CLI khi Lead/đồng đội kiểm chứng.")
                        .font(.caption)
                        .foregroundStyle(Palette.secondaryText)
                }
            }

            if session.supportsProviderRegistry, !selectedPreset.isEmpty {
                providerRegistrySection
            }
        }
    }

    private var advancedSummary: String {
        var parts = [trimmedTest.isEmpty ? "Cần tệp test" : "Test: \(trimmedTest)"]
        parts.append(executionPolicy == nil ? "lịch mặc định" : "lịch tự đặt")
        if workerQuestions { parts.append("worker được hỏi làm rõ") }
        return parts.joined(separator: " · ")
    }

    private var needsPreview: Bool { snapshot.assembly == nil || isPreviewStale }

    @ViewBuilder
    private var previewButton: some View {
        let button = Button("Xem trước đội") {
            Task {
                _ = await session.proposeTeam(
                    preset: selectedPreset,
                    test: trimmedTest,
                    workers: orderedSelectedWorkers,
                    workerQuestions: workerQuestions,
                    executionPolicy: executionPolicy
                )
            }
        }
        .disabled(!canPropose || orderedSelectedWorkers.isEmpty || orderedSelectedWorkers.count > 4)
        .help("Phân giải đội đã chọn tại Core (0 lượt gọi CLI). Yêu cầu chọn 1–4 worker.")
        if needsPreview {
            button.buttonStyle(.borderedProminent)
        } else {
            button
        }
    }

    private func assemblyPreview(_ assembly: CoreIPC.DiscoveryAssembly) -> some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(alignment: .firstTextBaseline) {
                Label("Bản xem trước đội từ Core (\(String(assembly.digest.prefix(10))))", systemImage: "checkmark.shield")
                    .font(.callout.bold())
                    .foregroundStyle(isPreviewStale ? Tone.attention.text : Tone.evidence.text)
                Spacer()
                Text("Preset: \(assembly.preset) · Test: \(assembly.test)")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }

            if isPreviewStale {
                Label("Cấu hình phía trên đã đổi so với bản xem trước hiện tại. Hãy xem trước lại trước khi yêu cầu lập kế hoạch.",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Tone.attention.text)
            }

            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Lý do chọn đội").font(.callout).bold()
                Text(assembly.reason).font(.callout).textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Mục tiêu chung đã khóa").font(.callout).bold()
                Text(assembly.goal)
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(Metrics.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.secondaryText.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
            }

            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Thành viên trong run").font(.callout).bold()
                ForEach(assembly.team, id: \.name) { agent in
                    agentRow(agent)
                }
            }

            if let policy = assembly.executionPolicy {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Lịch thực thi đã xem trước").font(.callout).bold()
                    ExecutionPolicySummary(policy: policy)
                    ForEach(assemblyPolicyIssues, id: \.self) { issue in
                        Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(Tone.error.text)
                    }
                }
            }

            if assembly.workerQuestions == true {
                Label("Câu hỏi làm rõ của worker: Đã bật (khóa trong mã băm đội)", systemImage: "questionmark.bubble")
                    .font(.callout)
                    .foregroundStyle(Tone.active.text)
            }

            if snapshot.runId == nil {
                HStack(spacing: Metrics.md) {
                    Button(isStartingPlan ? "Đang yêu cầu Lead lập kế hoạch…" : "Yêu cầu Lead lập kế hoạch") {
                        Task {
                            isStartingPlan = true
                            defer { isStartingPlan = false }
                            if let runID = await workspace.startDiscoveryPlan(assemblyDigest: assembly.digest) {
                                onRunStarted(runID)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canStartPlan)
                    .help("Gọi v1.design_start_plan với đúng mã băm đội này để tạo 1 run tương tác. Worker vẫn chờ bạn duyệt kế hoạch.")

                    Text("Tạo run gắn với hội thoại này và mở kế hoạch để bạn duyệt riêng.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
        }
    }

    private func agentRow(_ agent: CoreIPC.Agent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Metrics.sm) {
                Text(agent.name).bold()
                Text(roleLabel(agent.role))
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText)
                Text(DiscoveryText.agentLine(agent))
                    .font(.callout)
            }
            Text(DesignReviewText.grantsSummary(for: agent))
                .font(.caption)
                .foregroundStyle(Palette.secondaryText)
            if let skills = agent.skills, !skills.isEmpty {
                let pinCount = agent.skillPins?.count ?? 0
                Text("Skills: \(skills.joined(separator: ", "))\(pinCount > 0 ? " · đã ghim \(pinCount) SHA-256" : "")")
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText)
            }
            if agent.role == .worker {
                let diff = DesignReviewText.fallbackSummary(
                    for: agent,
                    in: presetTeam.isEmpty ? nil : presetTeam
                )
                if !diff.retained.isEmpty || !diff.removed.isEmpty {
                    let retained = diff.retained.isEmpty ? "không" : diff.retained.joined(separator: ", ")
                    let removed = diff.removed.isEmpty ? "" : " · đã bỏ ngoài đội: \(diff.removed.joined(separator: ", "))"
                    Text("Fallback giữ lại: \(retained)\(removed)")
                        .font(.caption)
                        .foregroundStyle(diff.removed.isEmpty ? Palette.secondaryText : Tone.attention.text)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func roleLabel(_ role: CoreIPC.Role) -> String {
        switch role {
        case .lead: "AI Lead"
        case .worker: "Worker"
        case .reviewer: "Reviewer độc lập"
        }
    }

    private func workerBinding(_ name: String) -> Binding<Bool> {
        Binding(
            get: { selectedWorkers.contains(name) },
            set: { checked in
                if checked { selectedWorkers.insert(name) } else { selectedWorkers.remove(name) }
            }
        )
    }

    /// The team picked in the message box or just saved for this Lead, else the first one.
    private func chooseTeam() async {
        let picked = ChatDefaults.load(project: workspace.canonicalProject)?.team.flatMap { workspace.teams.contains($0) ? $0 : nil }
        guard selectedPreset.isEmpty || (presetMissesLead && picked != nil && picked != selectedPreset),
              let initial = snapshot.assembly?.preset ?? picked ?? workspace.teams.first else { return }
        selectedPreset = initial
        await loadPreset(initial)
    }

    private func loadPreset(_ name: String) async {
        guard !name.isEmpty else { presetTeam = []; return }
        loadingPreset = true
        defer { loadingPreset = false }
        if let loaded = await workspace.team(named: name) {
            presetTeam = loaded
            for runtime in workspace.presetRuntimes { await workspace.catalog(for: runtime) }
            let workerNames = loaded.filter { $0.role == .worker }.map(\.name)
            routeOrder = workerNames
            let valid = Set(workerNames)
            selectedWorkers = selectedWorkers.intersection(valid)
            if selectedWorkers.isEmpty {
                if let assembly = snapshot.assembly, assembly.preset == name {
                    selectedWorkers = Set(assembly.team.filter { $0.role == .worker }.map(\.name)).intersection(valid)
                } else {
                    selectedWorkers = Set(loaded.filter { $0.role == .worker }.prefix(4).map(\.name))
                }
            }
            if session.supportsProviderRegistry {
                await refreshRegistry(preset: name)
            }
        }
    }

    private func refreshRegistry(preset: String) async {
        guard session.supportsProviderRegistry, !preset.isEmpty else { registry = nil; return }
        loadingRegistry = true
        defer { loadingRegistry = false }
        do {
            registry = try await session.loadProviderRegistry(preset: preset)
            registryError = nil
        } catch {
            registryError = "Không đọc được danh mục nhà cung cấp thụ động."
        }
    }

    private var providerRegistrySection: some View {
        DisclosureGroup("Danh mục CLI thụ động & định tuyến ưu tiên (0 lượt gọi CLI)") {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                HStack {
                    Text("Chỉ đọc tệp thực thi và tối đa \(registry?.sampleLimit ?? 512) quan sát cũ; không tự đăng nhập, không dò hạn mức còn lại.")
                        .font(.caption)
                        .foregroundStyle(Palette.secondaryText)
                    Spacer()
                    Button(loadingRegistry ? "Đang đọc…" : "Đọc lại") {
                        Task { await refreshRegistry(preset: selectedPreset) }
                    }
                    .font(.caption)
                    .disabled(loadingRegistry)
                }
                if let registryError {
                    Text(registryError).font(.caption).foregroundStyle(Tone.error.text)
                }
                if let registry {
                    if !registry.leadMatches {
                        Label("Cấu hình Lead trong preset khác với CLI Lead của hội thoại này.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(Tone.attention.text)
                    }
                    ForEach(registry.profiles) { profile in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(profile.name) (\(roleLabel(profile.role))) · Đã cấu hình: \(DiscoveryText.provider(profile.primary.provider)) · \(ProviderRegistryText.configuredModel(profile.primary))")
                                .font(.caption.bold())
                            Text("Tệp thực thi: \(profile.primary.installed ? "có trên máy" : "không tìm thấy") · \(ProviderRegistryText.authEvidence(profile.primary))")
                                .font(.caption)
                                .foregroundStyle(Palette.secondaryText)
                            Text("Đã quan sát: \(profile.primary.responses) phản hồi, \(profile.primary.failures) lỗi · \(ProviderRegistryText.quotaSummary(profile.primary))")
                                .font(.caption)
                                .foregroundStyle(Palette.secondaryText)
                            if let blocked = ProviderRegistryText.blockedReason(profile.primary.blocked) {
                                Text(blocked).font(.caption).foregroundStyle(Tone.attention.text)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                if session.supportsTeamRoute {
                    Divider()
                    HStack(spacing: Metrics.sm) {
                        TextField("Chuyên môn", text: $routeSpecialty)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                        TextField("Đường dẫn bắt buộc (phân tách bằng dấu phẩy, tùy chọn)", text: $routePaths)
                            .textFieldStyle(.roundedBorder)
                    }
                    .font(.callout)
                }
            }
            .padding(.top, Metrics.xs)
        }
        .font(.callout)
    }

    private func syncFromAssembly() {
        guard let assembly = snapshot.assembly else { return }
        if selectedPreset != assembly.preset {
            selectedPreset = assembly.preset
            Task { await loadPreset(assembly.preset) }
        }
        testPath = assembly.test
        selectedWorkers = Set(assembly.team.filter { $0.role == .worker }.map(\.name))
        executionPolicy = assembly.executionPolicy
        workerQuestions = assembly.workerQuestions == true
    }

    private func isTeamOutstanding(_ payload: DiscoveryOutstanding.Payload) -> Bool {
        switch payload {
        case .teamPropose, .teamRoute, .designStartPlan: true
        default: false
        }
    }
}
