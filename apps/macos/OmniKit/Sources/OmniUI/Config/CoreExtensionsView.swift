import OmniCore
import SwiftUI

/// The project's skills, MCP servers and plugins as Core reads them, checked against one preset.
/// Reading never enables anything. Pinning saves the preset and affects future runs only.
struct CoreExtensionsView: View {
    let workspace: WorkspaceModel
    @State private var preset: String?
    @State private var team: [CoreIPC.Agent]?
    @State private var inventory: CoreIPC.Extensions?
    @State private var error: String?
    @State private var loading = false
    @State private var change: PinChange?

    /// One explicit pin edit, confirmed before saving. A mismatch is never replaced in one step.
    struct PinChange: Identifiable {
        let agent: String
        let pins: [String: String]?
        var id: String { agent }
    }

    var body: some View {
        Form {
            Section {
                Picker("Kiểm với preset", selection: $preset) {
                    Text("Chỉ kho dự án").tag(String?.none)
                    ForEach(workspace.teams, id: \.self) { Text($0).tag(Optional($0)) }
                }
                LabeledContent("Dự án") { Text(workspace.canonicalProject).monospaced().lineLimit(1).truncationMode(.head) }
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text) }
            } footer: {
                Text("Chỉ đọc khai báo trong dự án. Không bật skill, không chạy MCP hay plugin.")
                    .foregroundStyle(Palette.secondaryText)
            }
            if let inventory {
                sources(inventory)
                skills(inventory)
                if let team, !inventory.agents.isEmpty {
                    ForEach(team, id: \.name) { agent in
                        if let entry = inventory.agents[agent.name] { agentSection(agent, entry, inventory) }
                    }
                }
                declarations(inventory)
            } else if loading {
                Section { ProgressView().controlSize(.small) }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Kiểm tra lại", systemImage: "arrow.clockwise") { Task { await load() } }
            }
        }
        .task(id: preset) { await load() }
        .confirmationDialog(dialogTitle, isPresented: Binding { change != nil } set: { if !$0 { change = nil } },
                            presenting: change) { change in
            Button(change.pins == nil ? "Bỏ ghim và lưu preset" : "Ghim và lưu preset") { Task { await apply(change) } }
        } message: { change in
            Text(dialogMessage(change))
        }
    }

    // MARK: Sections

    private func sources(_ inventory: CoreIPC.Extensions) -> some View {
        Section("Nguồn khai báo") {
            ForEach([("skills", "Skills · .agents/skills"), ("mcp", "MCP · .mcp.json"), ("plugins", "Plugin · .claude/settings.json")], id: \.0) { key, title in
                let (word, symbol, tone) = Self.source(inventory.sources[key])
                LabeledContent(title) {
                    Label(word, systemImage: symbol).foregroundStyle(tone.text)
                }
            }
        }
    }

    private func skills(_ inventory: CoreIPC.Extensions) -> some View {
        Section {
            if inventory.skills.isEmpty {
                Text("Không có skill nào.").foregroundStyle(Palette.secondaryText)
            }
            ForEach(inventory.skills.keys.sorted(), id: \.self) { name in
                let skill = inventory.skills[name]!
                let (word, symbol, tone) = Self.skill(skill.status)
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 1) {
                        Label(word, systemImage: symbol).foregroundStyle(tone.text)
                        if let bytes = skill.bytes, let sha = skill.sha256 {
                            Text("\(Self.size(bytes)) · \(Digest.short(sha))").monospaced().font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                    }
                } label: {
                    Text(name).monospaced()
                }
            }
        } header: {
            Text("Skills trong dự án")
        } footer: {
            Text("Tối đa \(inventory.policy.maxSkills) skill và \(Self.size(inventory.policy.skillBytes)) mỗi agent. Đọc SKILL.md trước khi tin; mã băm chỉ phát hiện thay đổi, không nói skill an toàn.")
                .foregroundStyle(Palette.secondaryText)
        }
    }

    @ViewBuilder
    private func agentSection(_ agent: CoreIPC.Agent, _ entry: CoreIPC.Extensions.AgentInventory, _ inventory: CoreIPC.Extensions) -> some View {
        Section {
            LabeledContent("Trạng thái") {
                Label(entry.ready ? "Sẵn sàng" : "Chưa sẵn sàng",
                      systemImage: entry.ready ? "checkmark.circle.fill" : "exclamationmark.triangle")
                    .foregroundStyle(entry.ready ? Tone.evidence.text : Tone.attention.text)
            }
            ForEach(entry.issues, id: \.self) { issue in
                Text(Self.issue(issue)).font(.callout).foregroundStyle(Tone.attention.text)
            }
            LabeledContent("Skill đã chọn") {
                Text(entry.skills.isEmpty ? "không có" : entry.skills.joined(separator: ", ")).monospaced(!entry.skills.isEmpty)
            }
            if !entry.skills.isEmpty {
                LabeledContent("Dung lượng") {
                    Text("\(Self.size(entry.bytes)) / \(Self.size(inventory.policy.skillBytes))")
                        .foregroundStyle(entry.bytes > inventory.policy.skillBytes ? Tone.error.text : Palette.secondaryText)
                }
            }
            let pins = agent.skillPins ?? [:]
            ForEach(pins.keys.sorted(), id: \.self) { name in
                let current = entry.skillPins?[name]
                LabeledContent("Đã ghim \(name)") {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(Digest.short(pins[name]!)).monospaced()
                        if let current, current != pins[name] {
                            Text("Tệp hiện tại: \(Text(Digest.short(current)).monospaced()) · không khớp").font(.callout).foregroundStyle(Tone.error.text)
                        }
                    }
                }
            }
            if let recipients = Self.recipients(entry) {
                LabeledContent("Người nhận dự phòng") { Text(recipients).multilineTextAlignment(.trailing) }
            }
            if preset != nil, !entry.skills.isEmpty {
                HStack {
                    Spacer()
                    if !pins.isEmpty {
                        Button("Bỏ ghim") { change = PinChange(agent: agent.name, pins: nil) }
                    } else {
                        Button("Ghim \(entry.skills.count) skill") {
                            change = PinChange(agent: agent.name, pins: Self.pins(for: entry, saved: pins))
                        }
                        .disabled(Self.pins(for: entry, saved: pins) == nil)
                        .help("Chỉ ghim khi mọi skill đã chọn đều đọc được và vừa giới hạn.")
                    }
                }
            }
        } header: {
            Text("\(agent.name) · \(agent.role.title) · \(entry.provider.displayName)")
        }
    }

    private func declarations(_ inventory: CoreIPC.Extensions) -> some View {
        Section {
            if inventory.mcp.isEmpty && inventory.plugins.isEmpty {
                Text("Dự án không khai báo MCP hay plugin.").foregroundStyle(Palette.secondaryText)
            }
            ForEach(inventory.mcp.keys.sorted(), id: \.self) { name in
                LabeledContent {
                    Label("Đã khai báo · chưa hỗ trợ", systemImage: "minus.circle").foregroundStyle(Palette.secondaryText)
                } label: {
                    Label { Text(name).monospaced() } icon: { Image(systemName: "server.rack") }
                }
            }
            ForEach(inventory.plugins.keys.sorted(), id: \.self) { name in
                LabeledContent {
                    Label(inventory.plugins[name]!.configured ? "Bật trong cấu hình · Omni không chạy" : "Tắt trong cấu hình",
                          systemImage: "minus.circle").foregroundStyle(Palette.secondaryText)
                } label: {
                    Label { Text(name).monospaced() } icon: { Image(systemName: "puzzlepiece.extension") }
                }
            }
        } header: {
            Text("MCP và plugin")
        } footer: {
            Text("CLI của Omni tắt công cụ ngoài. Một tên được khai báo không chứng minh nó dùng được hay đã đăng nhập.")
                .foregroundStyle(Palette.secondaryText)
        }
    }

    // MARK: Actions

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let team = if let preset { await workspace.team(named: preset) } else { [CoreIPC.Agent]?.none }
            if preset != nil, team == nil { error = "Không đọc được preset"; return }
            inventory = try await workspace.inventory(team: team)
            self.team = team
            error = nil
        } catch {
            self.error = AppModel.message(for: error)
        }
    }

    /// Pins one agent in the saved preset, or removes its pins. Other agents keep theirs.
    private func apply(_ change: PinChange) async {
        guard let preset, var team = await workspace.team(named: preset),
              let index = team.firstIndex(where: { $0.name == change.agent }) else { return }
        team[index].skillPins = change.pins
        if await workspace.saveTeam(preset, team: team) { await load() }
        self.change = nil
    }

    private var dialogTitle: String {
        guard let change else { return "" }
        return change.pins == nil ? "Bỏ ghim skill của \(change.agent)?" : "Ghim skill của \(change.agent)?"
    }

    private func dialogMessage(_ change: PinChange) -> String {
        guard let pins = change.pins else {
            return "Preset \(preset ?? "") sẽ dùng nội dung skill hiện tại ở mỗi run. Ghim lại sau khi đã đọc bản mới."
        }
        let lines = pins.keys.sorted().map { "\($0)  \(Digest.short(pins[$0]!))" }
        return "Run mới sẽ dừng trước lượt đầu nếu nội dung đổi.\n" + lines.joined(separator: "\n")
    }

    // MARK: Wording

    /// A complete pin map from Core's current digests, or nil when any selected skill is
    /// unreadable or over budget, or the preset already pins this agent.
    static func pins(for entry: CoreIPC.Extensions.AgentInventory, saved: [String: String]) -> [String: String]? {
        guard !entry.skills.isEmpty, entry.issues.isEmpty, saved.isEmpty, let current = entry.skillPins,
              Set(current.keys) == Set(entry.skills) else { return nil }
        return current
    }

    static func recipients(_ entry: CoreIPC.Extensions.AgentInventory) -> String? {
        let workers = entry.fallbackWorkers ?? []
        let clis = (entry.fallbackClis ?? []).map { route in
            route.provider.displayName + (route.model.map { $0.isEmpty ? "" : " · \($0)" } ?? "")
        }
        let all = workers + clis
        return all.isEmpty ? nil : all.joined(separator: ", ")
    }

    static func source(_ raw: String?) -> (String, String, Tone) {
        switch raw {
        case "ok": ("Đọc được", "checkmark.circle", .evidence)
        case "absent": ("Không có", "minus.circle", .neutral)
        case "blocked": ("Bị chặn", "nosign", .error)
        default: ("Chưa rõ", "questionmark.circle", .neutral)
        }
    }

    static func skill(_ raw: String) -> (String, String, Tone) {
        switch raw {
        case "available": ("Đọc được", "checkmark.circle", .evidence)
        case "missing": ("Không thấy", "questionmark.circle", .attention)
        case "blocked": ("Bị chặn", "nosign", .error)
        default: (raw, "questionmark.circle", .neutral)
        }
    }

    static func issue(_ raw: String) -> String {
        switch raw {
        case "unavailable": "Có skill không thấy hoặc bị chặn."
        case "over_budget": "Tổng skill vượt giới hạn của một agent."
        case "pin_mismatch": "Nội dung skill khác bản đã ghim. Run mới sẽ dừng trước lượt đầu."
        default: raw
        }
    }

    static func size(_ bytes: Int) -> String {
        bytes < 1024 ? "\(bytes) B" : String(format: "%.1f KiB", Double(bytes) / 1024)
    }
}
