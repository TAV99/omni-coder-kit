import OmniCore
import SwiftUI

/// The squad in order: Lead, one to four workers, the reviewer.
struct TeamView: View {
    @Bindable var config: ConfigModel
    @Binding var selection: String?

    var body: some View {
        List(selection: $selection) {
            Section {
                ForEach(config.team) { member in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(Text(member.role).bold())  \(Text(member.kind.title).foregroundStyle(Palette.secondaryText))")
                        Text("\(member.runtime.displayName) · \(ModelName.display(member.model))")
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                    }
                    .padding(.vertical, 2)
                    .tag(member.role)
                }
            } header: {
                Text("Preset · \(config.presetName)")
            } footer: {
                HStack {
                    Button("Thêm worker", systemImage: "plus") { config.addWorker() }
                        .disabled(config.canAddWorker == false)
                    Button("Bớt worker", systemImage: "minus") {
                        if let selection { config.removeWorkers(named: [selection]) }
                    }
                    .disabled(config.canRemoveWorker == false || config.team.first { $0.role == selection }?.kind != .worker)
                    Spacer()
                    Text("1–4 worker").foregroundStyle(Palette.secondaryText)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .padding(.top, Metrics.sm)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if config.teamChanged {
                HStack {
                    Text("Đội đã sửa, chưa lưu. Bản mẫu: đội chỉ lưu trong app, Core chưa nhận.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    Spacer()
                    Button("Hoàn tác") { config.discardTeam() }
                    Button("Lưu đội") { config.saveTeam() }
                        .keyboardShortcut("s")
                }
                .padding(Metrics.lg)
                .background(.bar)
            }
        }
    }
}

extension TeamMember.Kind {
    var title: String {
        switch self {
        case .lead: "AI Lead"
        case .worker: "Worker"
        case .reviewer: "Reviewer"
        }
    }
}

/// One agent's runtime and model, and a read-only summary of what it may use.
struct TeamMemberInspector: View {
    @Bindable var config: ConfigModel
    let role: String
    let editPermissions: () -> Void

    var body: some View {
        if let index = config.team.firstIndex(where: { $0.role == role }) {
            let member = config.team[index]
            let permissions = config.permissions.roles.first { $0.role == role }
            InspectorPane(title: member.role, subtitle: member.kind.title) {
                Picker("Runtime", selection: $config.team[index].runtime) {
                    ForEach(Runtime.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .onChange(of: member.runtime) { _, runtime in
                    if ConfigModel.models(for: runtime).contains(config.team[index].model) == false {
                        config.team[index].model = ConfigModel.models(for: runtime).first ?? ""
                    }
                }
                Picker("Model", selection: $config.team[index].model) {
                    ForEach(ConfigModel.models(for: member.runtime), id: \.self) { Text(ModelName.display($0)).tag($0) }
                }
                if member.kind == .lead, config.leadChanged {
                    Label("Đổi Lead áp dụng từ run tiếp theo. Run đang chạy giữ Lead hiện tại và kế hoạch đã duyệt.", systemImage: "info.circle")
                        .font(.callout)
                }
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Được dùng").bold()
                    if let permissions {
                        Text("\(permissions.skills.values.count { $0 }) skill · \(permissions.mcp.values.count { [.read, .readOnly, .write, .required].contains($0) }) MCP · \(RolePermissions.supportsPlugins(on: member.runtime) ? "\(permissions.plugins.values.count { $0 }) plugin" : "plugin không hỗ trợ")")
                            .foregroundStyle(Palette.secondaryText)
                    } else {
                        Text("Chưa có quyền nào. Lưu đội rồi đặt quyền.").foregroundStyle(Palette.secondaryText)
                    }
                }
            } actions: {
                Button("Sửa trong Quyền…", action: editPermissions)
            }
        }
    }
}
