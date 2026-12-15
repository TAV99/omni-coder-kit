import OmniCore
import SwiftUI

enum ExtensionsTab: String, CaseIterable, Hashable {
    case skills, mcp, plugins, access

    var title: String {
        switch self {
        case .skills: "Skills"
        case .mcp: "MCP"
        case .plugins: "Plugin"
        case .access: "Quyền"
        }
    }
}

/// A selected skill, MCP server or plugin.
struct ExtensionItem: Hashable {
    var tab: ExtensionsTab
    var name: String
}

/// Skills, MCP servers and plugins, and the Quyền matrix that says which role may use which.
struct ExtensionsView: View {
    @Bindable var config: ConfigModel
    let model: AppModel
    @Binding var tab: ExtensionsTab
    @Binding var selection: ExtensionItem?
    @State private var showsAddMCP = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("Mục", selection: $tab) {
                ForEach(ExtensionsTab.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(Metrics.md)
            Divider()
            switch tab {
            case .skills: list(config.skillNames, usage: config.permissions.roles(usingSkill:))
            case .mcp:
                list(config.mcpNames, usage: config.permissions.roles(usingMCP:))
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        HStack {
                            Button("Thêm MCP…", systemImage: "plus") { showsAddMCP = true }
                            Spacer()
                        }
                        .padding(Metrics.md)
                        .background(.bar)
                    }
            case .plugins: list(config.pluginNames, usage: config.permissions.roles(usingPlugin:))
            case .access: AccessMatrix(config: config, model: model)
            }
        }
        .sheet(isPresented: $showsAddMCP) { AddMCPSheet(config: config) }
    }

    private func list(_ names: [String], usage: @escaping (String) -> [String]) -> some View {
        List(names, id: \.self, selection: $selection) { name in
            HStack(spacing: Metrics.md) {
                Text(name).monospaced()
                Spacer()
                if let issue = config.issues[name] { IssueLabel(issue: issue) }
                let roles = usage(name)
                Text(roles.isEmpty ? "chưa role nào" : roles.joined(separator: ", "))
                    .foregroundStyle(Palette.secondaryText)
            }
            .tag(ExtensionItem(tab: tab, name: name))
        }
    }
}

/// Which roles use the selected item, and where to change that.
struct ExtensionInspector: View {
    let config: ConfigModel
    let item: ExtensionItem
    let openAccess: () -> Void

    var body: some View {
        let draft = config.permissions
        InspectorPane(title: item.name, subtitle: item.tab.title) {
            if let issue = config.issues[item.name] {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    IssueLabel(issue: issue)
                    Text(issue.detail).font(.callout).foregroundStyle(Palette.secondaryText)
                }
            }
            if item.tab == .plugins {
                Text("Plugin là gói của Claude Code. Role chạy runtime khác không nạp được plugin.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Theo role").bold()
                ForEach(draft.roles, id: \.role) { role in
                    LabeledContent(role.role, value: value(for: role, in: draft))
                        .font(.callout)
                }
            }
        } actions: {
            Button("Sửa trong Quyền…", action: openAccess)
        }
    }

    private func value(for role: RolePermissions, in draft: PermissionDraft) -> String {
        switch item.tab {
        case .skills: role.skills[item.name] == true ? "Bật" : "Tắt"
        case .mcp: (role.mcp[item.name] ?? .none).title
        case .plugins: draft.pluginSupported(role: role.role) ? (role.plugins[item.name] == true ? "Bật" : "Tắt") : "—"
        case .access: ""
        }
    }
}

/// Adds an MCP server for this session. The secret is held in memory only; Keychain comes later.
struct AddMCPSheet: View {
    let config: ConfigModel
    @Environment(\.dismiss) private var dismiss
    @State private var server = NewMCPServer()

    var body: some View {
        Form {
            Section {
                TextField("Tên", text: $server.name, prompt: Text("linear"))
                TextField("Lệnh chạy", text: $server.command, prompt: Text("npx -y @linear/mcp"))
                    .monospaced()
                SecureField("Khóa API", text: $server.secret, prompt: Text("không bắt buộc"))
            } header: {
                Text("Thêm MCP server").font(.title3).bold()
            } footer: {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    if config.mcpNames.contains(server.name.trimmingCharacters(in: .whitespaces)) {
                        Text("Đã có server tên này.").foregroundStyle(Tone.error.text)
                    }
                    Text("Server mới tắt với mọi role. Bật ở bảng Quyền. Khóa chỉ giữ trong bộ nhớ của bản mẫu, không ghi ra đĩa.")
                        .foregroundStyle(Palette.secondaryText)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Hủy") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Thêm") {
                    config.addMCP(server)
                    dismiss()
                }
                .disabled(server.isValid(existing: config.mcpNames) == false)
            }
        }
    }
}
