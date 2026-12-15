import OmniCore
import SwiftUI

/// Roles across, skills, MCP servers and plugins down. A dot marks a changed value; changes apply from the next turn.
struct AccessMatrix: View {
    @Bindable var config: ConfigModel
    let model: AppModel

    private var roles: [RolePermissions] { config.permissions.roles }

    private func nameCell(_ name: String) -> some View {
        HStack(spacing: Metrics.xs) {
            Text(name).monospaced()
            if let issue = config.issues[name] {
                Image(systemName: issue.symbol)
                    .foregroundStyle(issue.tone.mark)
                    .help(issue.title)
                    .accessibilityLabel(issue.title)
            }
        }
    }

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Grid(alignment: .leading, horizontalSpacing: Metrics.xl, verticalSpacing: Metrics.sm) {
                GridRow {
                    Text("")
                    ForEach(roles, id: \.role) { role in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(role.role).bold()
                            Text(role.runtime.displayName).font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                    }
                }
                header("Skills")
                ForEach(config.skillNames, id: \.self) { name in
                    GridRow {
                        nameCell(name)
                        ForEach(roles, id: \.role) { role in
                            changed(config.permissions.isChanged(role: role.role, skill: name)) {
                                Toggle(name, isOn: Binding {
                                    role.skills[name] ?? false
                                } set: {
                                    config.permissions.setSkill(role: role.role, name: name, enabled: $0)
                                })
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                                .accessibilityLabel("\(name) cho \(role.role)")
                            }
                        }
                    }
                }
                header("MCP")
                ForEach(config.mcpNames, id: \.self) { name in
                    GridRow {
                        nameCell(name)
                        ForEach(roles, id: \.role) { role in
                            mcpCell(role: role, server: name)
                        }
                    }
                }
                header("Plugin")
                ForEach(config.pluginNames, id: \.self) { name in
                    GridRow {
                        nameCell(name)
                        ForEach(roles, id: \.role) { role in
                            if config.permissions.pluginSupported(role: role.role) {
                                changed(config.permissions.isChanged(role: role.role, plugin: name)) {
                                    Toggle(name, isOn: Binding {
                                        role.plugins[name] ?? false
                                    } set: {
                                        config.permissions.setPlugin(role: role.role, name: name, enabled: $0)
                                    })
                                    .labelsHidden()
                                    .toggleStyle(.checkbox)
                                    .accessibilityLabel("\(name) cho \(role.role)")
                                }
                            } else {
                                unsupported("\(role.runtime.displayName) không nạp được plugin của Claude Code.")
                            }
                        }
                    }
                }
            }
            .padding(Metrics.contentPadding)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                let count = config.permissions.changes.count
                Text(count == 0 ? "Chưa có thay đổi." : "\(count) thay đổi · áp dụng từ lượt tiếp theo của mỗi role")
                    .foregroundStyle(Palette.secondaryText)
                Spacer()
                Button("Hoàn tác") { config.permissions.discard() }
                    .disabled(count == 0)
                Button("Áp dụng") { Task { await config.applyPermissions(using: model) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s")
                    .disabled(count == 0 || model.canSendCommands == false)
            }
            .padding(Metrics.lg)
            .background(.bar)
        }
    }

    private func header(_ title: String) -> some View {
        GridRow {
            Text(title).font(.headline).padding(.top, Metrics.md)
        }
    }

    @ViewBuilder
    private func mcpCell(role: RolePermissions, server: String) -> some View {
        let access = role.mcp[server] ?? .none
        let original = config.permissions.previous(role: role.role, mcp: server) ?? .none
        switch original {
        case .unsupported:
            unsupported("\(role.runtime.displayName) chưa hỗ trợ MCP server này.")
        case .required:
            Label("Bắt buộc", systemImage: "lock")
                .foregroundStyle(Palette.secondaryText)
                .help("Omni cần server này để điều phối; không tắt được.")
        default:
            changed(config.permissions.isChanged(role: role.role, mcp: server), previous: original.title) {
                Picker("\(server) cho \(role.role)", selection: Binding {
                    access
                } set: {
                    config.permissions.setMCP(role: role.role, server: server, access: $0)
                }) {
                    ForEach(MCPAccess.choices(original: original), id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private func unsupported(_ reason: String) -> some View {
        Text("—")
            .foregroundStyle(Palette.secondaryText)
            .help(reason)
            .accessibilityLabel("Không hỗ trợ. \(reason)")
    }

    private func changed(_ isChanged: Bool, previous: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: Metrics.xs) {
            content()
            if isChanged {
                Circle().fill(.blue).frame(width: 6, height: 6)
                    .accessibilityLabel(previous.map { "Đã đổi, trước đây \($0)" } ?? "Đã đổi")
                    .help(previous.map { "Trước: \($0)" } ?? "Đã đổi")
            }
        }
    }
}
