import OmniCore
import SwiftUI

/// Saved presets on the Rust Core. Saving affects future runs only; a running job keeps its snapshot.
struct CoreTeamView: View {
    let workspace: WorkspaceModel
    @Binding var selection: String?
    /// The discovery Lead a new preset must keep, when the team step opened this page.
    var lead: CoreIPC.LeadRequirement?
    /// A Core that lets the Lead be chosen takes a team led by any CLI.
    private var requiredLead: CoreIPC.LeadRequirement? { workspace.client.supportsTeamLeadChoice ? nil : lead }
    @State private var name = ""
    @State private var team: [CoreIPC.Agent] = []
    @State private var saved: [CoreIPC.Agent] = []
    @State private var status: String?
    /// What the last applied template left for the person to fill.
    @State private var templateNote: String?

    var body: some View {
        // The save bar sits below the form, not over it, so it is always in view and takes its own clicks.
        VStack(spacing: 0) {
            form
            saveBar
        }
        .task(id: TeamPageKey(selection: selection, lead: lead)) { await load() }
        .onChange(of: team) { _, edited in if edited != saved { status = nil } }
    }

    private var form: some View {
        Form {
            Section {
                Picker("Preset", selection: $selection) {
                    Text("Preset mới").tag(String?.none)
                    ForEach(workspace.teams, id: \.self) { Text($0).tag(Optional($0)) }
                }
                TextField("Tên preset", text: $name)
                    .disabled(selection != nil)
                if selection == nil {
                    templateMenu
                    if let templateNote {
                        Text(templateNote).font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                }
                if let lead = requiredLead {
                    Label(DiscoveryText.leadRequirement(lead), systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(team.contains { $0.keeps(lead) } ? Palette.secondaryText : Tone.attention.text)
                }
                if let facts = workspace.model.desktop?.facts, facts.isActive {
                    Label("Run #\(workspace.model.run?.id ?? "") đang chạy với đội đã chụp lúc tạo. Lưu ở đây chỉ áp dụng cho run mới.",
                          systemImage: "lock")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                }
            }
            ForEach(Array(team.enumerated()), id: \.offset) { index, agent in
                Section {
                    AgentEditor(agent: agentBinding(index, shown: agent), workspace: workspace)
                    Button("Bỏ \(agent.name)", role: .destructive) {
                        if team.indices.contains(index) { team.remove(at: index) }
                    }
                }
            }
            Section {
                Button("Thêm agent") {
                    team.append(CoreIPC.Agent(name: "Worker\(team.count + 1)", role: .worker, provider: .claude))
                }
                ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.circle").foregroundStyle(Tone.error.text) }
                if let error = workspace.readError { Text(error).font(.callout).foregroundStyle(Tone.error.text) }
            } footer: {
                Text(workspace.client.supportsModelCatalog
                     ? "Chỉ kết nối CLI. Model và effort lấy từ danh sách mỗi CLI trả về (xem CLI và model). Omni không kiểm tra hạn mức."
                     : "Chỉ kết nối CLI. Model là tên cấu hình cho CLI; Omni không kiểm tra model có sẵn hay hạn mức.")
                    .foregroundStyle(Palette.secondaryText)
            }
        }
        .formStyle(.grouped)
    }

    /// Ready-made multi-model teams. A template whose CLI is not ready, or whose Lead differs
    /// from the conversation's, stays listed with the reason.
    private var templateMenu: some View {
        LabeledContent("Mẫu đội") {
            Menu("Dùng mẫu đội") {
                ForEach(TeamTemplate.all) { template in
                    let reason = template.unavailable(lead: requiredLead, status: workspace.cliStatus)
                    Button(reason.map { "\(template.title) — \($0)" } ?? template.title) { apply(template) }
                        .disabled(reason != nil)
                }
            }
            .fixedSize()
        }
    }

    private func apply(_ template: TeamTemplate) {
        team = template.team(lead: requiredLead)
        if name.trimmingCharacters(in: .whitespaces).isEmpty, !workspace.teams.contains(template.presetName) {
            name = template.presetName
        }
        templateNote = "Đã điền mẫu “\(template.title)”. Điền Tệp chính cho mỗi worker rồi lưu."
    }

    private var saveBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: Metrics.md) {
                Text(saveHint)
                    .font(.callout)
                    .foregroundStyle(problems.isEmpty ? Palette.secondaryText : Tone.attention.text)
                    .lineLimit(2)
                Spacer()
                Button(isSaved ? "Đã lưu" : "Lưu preset") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!problems.isEmpty || isSaved)
                    .help("Lưu preset (⌘S). Chỉ áp dụng cho run mới.")
            }
            .padding(.horizontal, Metrics.inspectorPadding)
            .padding(.vertical, Metrics.md)
        }
        .background(.bar)
    }

    private var isSaved: Bool { team == saved && selection != nil }

    private var saveHint: String {
        if let status { return status }
        if !problems.isEmpty { return "Sửa \(problems.count) lỗi phía trên trước khi lưu." }
        return isSaved ? "Preset đã lưu. Run mới sẽ dùng đội này." : "Có thay đổi chưa lưu."
    }

    /// Core repeats these checks; the editor keeps invalid input so it can be fixed.
    private var problems: [String] {
        var issues: [String] = []
        let preset = (selection ?? name).trimmingCharacters(in: .whitespaces)
        if !Self.validName(preset) { issues.append("Tên preset: chữ, số, khoảng trắng giữa, gạch ngang, gạch dưới; tối đa 80 byte.") }
        let names = team.map { $0.name.lowercased() }
        if team.contains(where: { !Self.validName($0.name) }) { issues.append("Tên agent không hợp lệ.") }
        if Set(names).count != names.count || names.contains("core") { issues.append("Tên agent phải khác nhau và không dùng “Core”.") }
        if team.filter({ $0.role == .lead }).count != 1 { issues.append("Cần đúng một Lead.") }
        if !team.contains(where: { $0.role == .reviewer }) { issues.append("Cần một reviewer.") }
        if !team.contains(where: { $0.role == .worker }) { issues.append("Cần ít nhất một worker.") }
        if let editor = team.first(where: { $0.permission == .edit && $0.editTargets.isEmpty }) {
            issues.append("\(editor.name) có quyền “sửa” nên cần Tệp chính, ví dụ src/sum.js.")
        }
        if let issue = team.lazy.compactMap({ CoreIPC.ModelOption.problem($0, catalogs: self.workspace.catalogs) }).first {
            issues.append(issue)
        }
        if let agent = team.first(where: { !$0.pinsMatchSkills }) {
            issues.append("Skill đã ghim của \(agent.name) không khớp danh sách skill. Ghim lại bằng lệnh pin-skills trong terminal.")
        }
        return issues
    }

    /// A removed row may still be read once while SwiftUI tears it down; it then shows its last value.
    private func agentBinding(_ index: Int, shown: CoreIPC.Agent) -> Binding<CoreIPC.Agent> {
        Binding { team.indices.contains(index) ? team[index] : shown } set: {
            if team.indices.contains(index) { team[index] = $0 }
        }
    }

    nonisolated static func validName(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 80 && text == text.trimmingCharacters(in: .whitespaces)
            && text.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" }
    }

    private func load() async {
        status = nil
        templateNote = nil
        guard let selection else {
            name = ""
            var leadAgent = CoreIPC.Agent(name: "Lead", role: .lead, provider: lead?.provider ?? .codex)
            if let model = lead?.model, !model.isEmpty { leadAgent.model = model }
            if let effort = lead?.effort, !effort.isEmpty { leadAgent.effort = effort }
            // A discovery run develops against a test file, so its worker writes code.
            team = [leadAgent,
                    CoreIPC.Agent(name: "Worker", role: .worker, provider: .claude,
                                  permission: lead == nil ? .prompt : .edit),
                    CoreIPC.Agent(name: "Reviewer", role: .reviewer, provider: .codex)]
            saved = []
            return
        }
        name = selection
        team = await workspace.team(named: selection) ?? []
        saved = team
    }

    private func save() async {
        status = nil
        let preset = (selection ?? name).trimmingCharacters(in: .whitespaces)
        if await workspace.saveTeam(preset, team: team) {
            saved = team
            selection = preset
            status = lead == nil ? "Đã lưu \(preset). Run mới sẽ dùng đội này."
                : "Đã lưu \(preset). Quay lại cuộc trò chuyện để dùng đội này."
            if let lead, requiredLead == nil || team.contains(where: { $0.keeps(lead) }) {
                ChatDefaults(lead: lead, team: preset).save(project: workspace.canonicalProject)
            }
        }
    }
}

private struct TeamPageKey: Equatable {
    let selection: String?
    let lead: CoreIPC.LeadRequirement?
}

/// One agent of a preset. Provider is always a local CLI; no paid API switch exists.
struct AgentEditor: View {
    @Binding var agent: CoreIPC.Agent
    var workspace: WorkspaceModel?

    var body: some View {
        TextField("Tên", text: $agent.name)
        Picker("Vai trò", selection: $agent.role) {
            ForEach([CoreIPC.Role.lead, .worker, .reviewer], id: \.self) { Text($0.title).tag($0) }
        }
        .onChange(of: agent.role) { _, role in
            // Only the Lead and reviewer take CLI routes; workers use worker fallbacks.
            if role == .worker { agent.fallbackClis = nil } else { agent.fallbackWorkers = nil }
        }
        Picker("CLI", selection: $agent.provider) {
            ForEach(Runtime.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        .onChange(of: agent.provider) { _, provider in
            // Routes must differ from the primary CLI.
            agent.fallbackClis?.removeAll { $0.provider == provider }
            if agent.fallbackClis?.isEmpty == true { agent.fallbackClis = nil }
            // A model belongs to one CLI's catalog.
            if workspace?.client.supportsModelCatalog == true {
                agent.model = nil
                agent.effort = nil
            }
        }
        Picker("Quyền", selection: $agent.permission) {
            ForEach([CoreIPC.Permission.prompt, .read, .propose, .edit], id: \.self) { Text($0.title).tag($0) }
        }
        .disabled(agent.role != .worker)
        .help(agent.role == .worker ? "" : "Lead và reviewer chỉ trả lời.")
        CatalogModelPicker(title: "Model", runtime: agent.provider, model: $agent.model, effort: $agent.effort, workspace: workspace)
        optional("Tệp chính", \.scope, prompt: "src/app.js", mono: true)
        optional("Chỉ dẫn", \.instructions, prompt: "không bắt buộc")
        list("Skills", \.skills)
        if let pins = agent.skillPins, !pins.isEmpty {
            LabeledContent("Skill đã ghim") {
                Text(agent.pinsMatchSkills ? "\(pins.count) skill, kiểm theo SHA-256" : "Không khớp danh sách skill")
                    .foregroundStyle(agent.pinsMatchSkills ? Palette.secondaryText : Tone.error.text)
            }
        }
        if agent.role == .worker {
            list("Sửa thêm", \.editFiles, mono: true)
            list("Tạo mới", \.createFiles, mono: true)
            list("Dùng chung", \.sharedFiles, mono: true)
            list("Worker dự phòng", \.fallbackWorkers)
        } else {
            fallbackRoutes
        }
    }

    /// Ordered CLI routes for this role. Each one receives this role's prompt and material.
    @ViewBuilder
    private var fallbackRoutes: some View {
        let routes = agent.fallbackClis ?? []
        LabeledContent("CLI dự phòng") {
            VStack(alignment: .trailing, spacing: 2) {
                ForEach(Runtime.allCases.filter { $0 != agent.provider }, id: \.self) { provider in
                    let index = routes.firstIndex { $0.provider == provider }
                    Toggle(isOn: Binding {
                        index != nil
                    } set: { on in
                        var next = agent.fallbackClis ?? []
                        if on { next.append(CoreIPC.FallbackCLI(provider: provider, model: nil)) }
                        else { next.removeAll { $0.provider == provider } }
                        agent.fallbackClis = next.isEmpty ? nil : next
                    }) {
                        Text("\(index.map { "\($0 + 1). " } ?? "")\(provider.displayName)")
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
        ForEach(Array(routes.enumerated()), id: \.element.provider) { index, route in
            CatalogModelPicker(title: "\(index + 1). \(route.provider.displayName)", runtime: route.provider,
                        model: routeBinding(index, \.model), effort: routeBinding(index, \.effort), workspace: workspace)
        }
        if !routes.isEmpty {
            Text("Theo thứ tự đã chọn, chỉ khi CLI trước lỗi. Mỗi CLI ở đây nhận prompt và dữ liệu của vai trò này.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    /// A route removed while SwiftUI still reads it shows nothing and takes no writes.
    private func routeBinding(_ index: Int, _ path: WritableKeyPath<CoreIPC.FallbackCLI, String?>) -> Binding<String?> {
        Binding {
            agent.fallbackClis.flatMap { $0.indices.contains(index) ? $0[index][keyPath: path] : nil }
        } set: { value in
            guard var routes = agent.fallbackClis, routes.indices.contains(index) else { return }
            routes[index][keyPath: path] = value
            agent.fallbackClis = routes
        }
    }

    private func optional(_ title: String, _ path: WritableKeyPath<CoreIPC.Agent, String?>, prompt: String, mono: Bool = false) -> some View {
        LabeledContent(title) {
            TextField(title, text: Binding { agent[keyPath: path] ?? "" } set: { agent[keyPath: path] = $0.isEmpty ? nil : $0 },
                      prompt: Text(prompt))
                .labelsHidden()
                .monospaced(mono)
                .multilineTextAlignment(.trailing)
        }
    }

    private func list(_ title: String, _ path: WritableKeyPath<CoreIPC.Agent, [String]?>, mono: Bool = false) -> some View {
        LabeledContent(title) {
            TextField(title, text: Binding {
                (agent[keyPath: path] ?? []).joined(separator: ", ")
            } set: { text in
                let items = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                agent[keyPath: path] = items.isEmpty ? nil : items
            }, prompt: Text("cách nhau bằng dấu phẩy"))
            .labelsHidden()
            .monospaced(mono)
            .multilineTextAlignment(.trailing)
        }
    }
}

/// What Core's probe can prove: the CLI printed a version. Login, models and quota stay unknown.
struct CoreProvidersView: View {
    let workspace: WorkspaceModel

    /// Core's probe notes are English; the known ones get a Vietnamese line,
    /// and the common "detected" note is dropped because the footnote says it.
    static func detail(_ text: String) -> String? {
        switch text.trimmingCharacters(in: .whitespaces) {
        case "": nil
        case "CLI detected. Login and quota unchecked.": nil
        default: text
        }
    }

    /// What one run observed. Nothing here is inferred from a version or a single success.
    static func observed(_ report: CoreIPC.ProviderReport, run: Int64?) -> String {
        guard run != nil else { return "Đăng nhập và hạn mức: chưa rõ" }
        let auth = switch report.auth {
        case "sign_in_required": "cần đăng nhập"
        case "response_observed": "đã thấy phản hồi"
        default: "chưa rõ"
        }
        let quota = report.quota == "exhausted" ? "hết trong run này" : "chưa rõ"
        let calls = report.observations.map { "\($0) lượt gọi" } ?? "chưa gọi"
        let model = report.lastModel.map { $0.isEmpty ? "model mặc định" : $0 }.map { " · \($0)" } ?? ""
        return "Đăng nhập: \(auth) · hạn mức: \(quota) · \(calls)\(model)"
    }

    var body: some View {
        Form {
            Section {
                if let providers = workspace.providers {
                    ForEach(providers, id: \.provider) { provider in
                        LabeledContent {
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(provider.available ? provider.version : "Không tìm thấy").monospaced(provider.available)
                                if let detail = Self.detail(provider.detail) {
                                    Text(detail).font(.callout).foregroundStyle(Palette.secondaryText).lineLimit(2)
                                }
                                if let report = workspace.reports?[provider.provider] {
                                    Text(Self.observed(report, run: workspace.reportsRun))
                                        .font(.callout)
                                        .foregroundStyle(report.quota == "exhausted" || report.auth == "sign_in_required"
                                                         ? Tone.attention.text : Palette.secondaryText)
                                        .multilineTextAlignment(.trailing)
                                }
                            }
                        } label: {
                            Label {
                                Text(provider.provider.displayName)
                            } icon: {
                                Image(systemName: provider.available ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundStyle(provider.available ? Tone.evidence.mark : Tone.error.mark)
                            }
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            } header: {
                Text("CLI trên máy này")
            } footer: {
                Text(workspace.reportsRun == nil
                     ? "“Có” nghĩa là CLI in ra phiên bản. Đăng nhập, model có sẵn và hạn mức: không rõ. Không có API trả phí."
                     : "“Có” nghĩa là CLI in ra phiên bản. Đăng nhập và hạn mức chỉ là điều run #\(workspace.reportsRun!) quan sát được, không phải số dư hay giờ hồi. Không có API trả phí.")
                    .foregroundStyle(Palette.secondaryText)
            }
            if let error = workspace.readError {
                Section { Text(error).foregroundStyle(Tone.error.text) }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Kiểm tra lại", systemImage: "arrow.clockwise") { Task { await workspace.probe() } }
            }
        }
        .task { if workspace.providers == nil { await workspace.probe() } }
    }
}
