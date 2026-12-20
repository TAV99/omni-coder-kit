import OmniCore
import SwiftUI

/// The parent resets this view on project change. Requests always carry the
/// immutable project and the pin captured when the user selected a server.
struct MCPSettingsView: View {
    let client: RustCoreClient
    let project: String
    @State private var inventory: CoreIPC.MCPInventory?
    @State private var busy = false
    @State private var failure: String?
    @State private var showAdd = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Label("Dự án", systemImage: "folder").bold()
                    Text(verbatim: project).monospaced().lineLimit(1).truncationMode(.head).help(project)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Quét lại", systemImage: "arrow.clockwise") { perform(nil) }
                    Button("Thêm từ JSON…") { showAdd = true }
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text)
                }
                if let inventory {
                    MCPSettingsContent(project: project, inventory: inventory, send: perform)
                }
            }
            .frame(maxWidth: 850, alignment: .leading)
            .padding(24)
            .disabled(busy)
        }
        .task { await load(nil) }
        .sheet(isPresented: $showAdd) {
            MCPEntrySheet(title: "Thêm một máy chủ MCP", secret: false) {
                perform(.init(project: project, action: .add, value: $0))
            }
        }
    }

    private func perform(_ change: CoreIPC.MCPChange?) {
        Task { await load(change) }
    }

    private func load(_ change: CoreIPC.MCPChange?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        if let change {
            do {
                try await client.configureMCP(change)
            } catch {
                // Never echo user-entered JSON, secret values or server output.
                switch change.action {
                case .add: failure = "Chưa thêm máy chủ. Kiểm tra định dạng mcpServers và tên trùng."
                case .secret: failure = "Chưa lưu khóa. Kiểm tra quyền truy cập Keychain."
                case .authorize: failure = "Chưa đăng nhập được. Kiểm tra máy chủ và thử lại."
                case .refresh: failure = "Không tải được công cụ. Kiểm tra đăng nhập, đường dẫn hoặc kết nối."
                default: failure = "Chưa xác nhận được thay đổi. Kiểm tra cấu hình mới nhất trước khi thử lại."
                }
            }
        }
        guard !Task.isCancelled else { return }
        do {
            inventory = try await client.mcpInventory(project: project)
        } catch {
            inventory = nil
            failure = "Không đọc được cấu hình MCP từ Core. Hãy quét lại."
        }
    }
}

struct MCPSettingsContent: View {
    let project: String
    let inventory: CoreIPC.MCPInventory
    let send: (CoreIPC.MCPChange) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Số lần gọi MCP tối đa mỗi run").font(.headline)
                Spacer()
                Picker("Giới hạn", selection: Binding(get: { inventory.limit }, set: {
                    send(.init(project: project, action: .limit, limit: $0))
                })) {
                    ForEach(1...3, id: \.self) { Text(String($0)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 140)
            }
            Text("Cả đội dùng chung giới hạn này. Chỉ công cụ đọc đã được bạn duyệt mới có thể bỏ qua xác nhận từng lần.")
                .foregroundStyle(Palette.secondaryText)
            Divider()
            Text("Máy chủ trong dự án").font(.title3.bold())
            if inventory.servers.isEmpty {
                Text("Chưa có máy chủ. Nhập từ danh sách bên dưới hoặc thêm bằng JSON.")
            }
            ForEach(inventory.servers) { server in
                MCPServerCard(project: project, server: server, send: send)
            }
            Divider()
            Text("Tìm thấy trong các trợ lý").font(.title3.bold())
            Text("Omni chỉ đọc cấu hình Claude Code, Codex và Antigravity. Máy chủ vừa nhập sẽ ở trạng thái tắt.")
                .foregroundStyle(Palette.secondaryText)
            if inventory.found.isEmpty {
                Text("Không có máy chủ mới để nhập.")
            }
            ForEach(inventory.found) { server in
                HStack {
                    MCPIdentity(server: server)
                    Spacer()
                    Button("Nhập vào dự án") {
                        send(.init(project: project, action: .import, server: server))
                    }
                }
                Divider()
            }
        }
    }
}

struct MCPIdentity: View {
    let server: CoreIPC.MCPServer

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: server.name).font(.headline)
                Text(verbatim: server.origin).foregroundStyle(Palette.secondaryText)
            }
            Text(verbatim: server.url ?? ([server.command ?? ""] + server.args).joined(separator: " "))
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
        }
    }
}

struct MCPEntrySheet: View {
    let title: String
    let secret: Bool
    let submit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: title).font(.title2.bold())
            if secret {
                Text("Core lưu giá trị trong Keychain. Worker không nhận được khóa này.")
                SecureField("Giá trị mới", text: $value)
            } else {
                Text("Chỉ dán một cấu hình. Bỏ giá trị bí mật và nhập riêng vào Keychain sau khi thêm.")
                Text(verbatim: #"{"mcpServers":{"docs":{"url":"https://example.org/mcp"}}}"#)
                    .font(.caption.monospaced()).textSelection(.enabled)
                TextEditor(text: $value).font(.body.monospaced()).frame(height: 145)
            }
            HStack {
                Spacer()
                Button("Hủy") { value = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button(secret ? "Lưu vào Keychain" : "Thêm máy chủ") {
                    submit(value)
                    value = ""
                    dismiss()
                }
                .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 530)
    }
}
