import OmniCore
import SwiftUI

extension CoreIPC.MCPRole {
    var title: String {
        switch self {
        case .lead: "Lead"
        case .worker: "Worker"
        case .reviewer: "Reviewer"
        }
    }
}

struct MCPServerCard: View {
    let project: String
    let server: CoreIPC.MCPServer
    let send: (CoreIPC.MCPChange) -> Void
    @State private var secretKey: String?
    @State private var removing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                MCPIdentity(server: server)
                Spacer()
                Toggle(server.enabled ? "Đang bật" : "Đang tắt", isOn: Binding(get: { server.enabled }, set: {
                    send(.init(project: project, action: .enable, server: server, enabled: $0))
                })).toggleStyle(.switch).fixedSize()
            }
            HStack {
                Button("Tải công cụ", systemImage: "arrow.clockwise") {
                    send(.init(project: project, action: .refresh, server: server))
                }
                if server.url != nil {
                    Button("Đăng nhập OAuth…") {
                        send(.init(project: project, action: .authorize, server: server))
                    }
                }
                Spacer()
                Button("Gỡ khỏi dự án…", role: .destructive) { removing = true }
                    .confirmationDialog("Gỡ \(server.name) và các quyền đã cấp?", isPresented: $removing) {
                        Button("Gỡ khỏi dự án", role: .destructive) {
                            send(.init(project: project, action: .remove, server: server))
                        }
                    }
            }
            Text("Tải công cụ sẽ chạy lệnh hoặc kết nối máy chủ. Chỉ tiếp tục nếu bạn tin nguồn này.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
            if server.standingEligible != true {
                Text("Với máy chủ này, Core yêu cầu xác nhận mỗi lần gọi, kể cả khi chỉ đọc.")
                    .font(.callout).foregroundStyle(Tone.attention.text)
            }
            if server.enabled || !server.grants.isEmpty {
                Text("Tắt máy chủ hoặc đổi thông tin đăng nhập sẽ thu hồi quyền đọc tự động.")
                    .font(.callout).foregroundStyle(Tone.attention.text)
            }
            ForEach(Array(Set(server.env + server.headers)).sorted(), id: \.self) { key in
                HStack {
                    Label(key, systemImage: "key").font(.body.monospaced())
                    Spacer()
                    Button("Nhập khóa…") { secretKey = key }
                }
            }
            Divider()
            Text("Vai trò được gọi máy chủ này").font(.headline)
            HStack(spacing: 20) {
                ForEach(CoreIPC.MCPRole.allCases, id: \.self) { role in
                    Toggle(role.title, isOn: Binding(get: { server.roles.contains(role.rawValue) }, set: {
                        send(.init(project: project, action: .role, server: server, role: role, enabled: $0))
                    }))
                }
            }.toggleStyle(.checkbox)
            if server.tools.isEmpty {
                Text("Chưa có công cụ. Tải danh sách để kiểm tra và cấp quyền.").foregroundStyle(Palette.secondaryText)
            }
            ForEach(server.tools, id: \.name) { tool in
                Divider()
                operation(tool)
            }
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
        .sheet(isPresented: Binding(get: { secretKey != nil }, set: { if !$0 { secretKey = nil } })) {
            if let key = secretKey {
                MCPEntrySheet(title: "\(server.name) · \(key)", secret: true) {
                    send(.init(project: project, action: .secret, server: server, key: key, value: $0))
                }
            }
        }
    }

    @ViewBuilder private func operation(_ tool: CoreIPC.MCPTool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: tool.name).font(.body.monospaced().bold())
                Spacer()
                Text(tool.readOnly ? "Khai báo chỉ đọc" : "Xác nhận từng lần")
                    .font(.callout).foregroundStyle(tool.readOnly ? Tone.evidence.text : Tone.attention.text)
            }
            if !tool.description.isEmpty {
                Text(verbatim: tool.description).textSelection(.enabled)
            }
            DisclosureGroup("Tham số do máy chủ khai báo") {
                Text(verbatim: schema(tool)).font(.caption.monospaced()).textSelection(.enabled)
            }
            if tool.readOnly && server.standingEligible == true {
                Text("Cho phép đọc không cần hỏi lại trong dự án").font(.callout.bold())
                HStack(spacing: 20) {
                    ForEach(CoreIPC.MCPRole.allCases, id: \.self) { role in
                        Toggle(role.title, isOn: Binding(get: {
                            server.permits(role, operation: tool.name)
                        }, set: {
                            send(.init(project: project, action: .grant, server: server, role: role,
                                       operation: tool.name, enabled: $0))
                        }))
                        .disabled(!server.roles.contains(role.rawValue))
                    }
                }.toggleStyle(.checkbox)
            }
        }
    }

    private func schema(_ tool: CoreIPC.MCPTool) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(tool.inputSchema) else { return "Không đọc được tham số." }
        return String(decoding: data, as: UTF8.self)
    }
}
