import OmniCore
import SwiftUI

/// One Lead lookup in the conversation (P12). Decisions exist only while Core's live gate is this
/// request and version; everything else is a compact receipt without arguments, paths or output.
struct ToolRequestView: View {
    let model: AppModel
    let summary: CoreIPC.ToolSummary
    let lead: String
    @State private var submitting = false

    private var gate: CoreIPC.Gate? { model.desktop?.gate }
    private var live: Bool {
        gate?.isTool == true && gate?.requestId == summary.requestId && gate?.version == summary.version
            && summary.state == "pending"
    }
    private var preview: CoreIPC.ToolRequest? {
        model.desktop?.toolPreview.flatMap { $0.requestId == summary.requestId && $0.version == summary.version ? $0 : nil }
    }
    private var pending: PendingToolDecision? {
        model.desktop?.pendingTool.flatMap { $0.requestId == summary.requestId && $0.version == summary.version ? $0 : nil }
    }
    private var paused: Bool { model.desktop?.status != "running" }
    private var decidable: Bool {
        live && preview != nil && pending == nil && !submitting && model.canSendCommands && !paused
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(alignment: .firstTextBaseline) {
                Text(live ? "\(lead) xin tra cứu một lần" : "Tra cứu \(summary.requestId)").bold()
                Spacer()
                Label(stateTitle, systemImage: stateSymbol)
                    .font(.callout)
                    .foregroundStyle(stateTone.text)
            }
            if live {
                if let preview {
                    ToolPreviewFacts(preview: preview)
                } else {
                    Text("Đang đọc chi tiết yêu cầu từ Core…").foregroundStyle(Palette.secondaryText)
                }
                footer
            } else {
                receipt
            }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .background(Palette.secondaryText.opacity(0.08), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Yêu cầu tra cứu \(summary.requestId) của \(lead), \(stateTitle)")
    }

    private var receipt: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text("\(ToolText.name(summary.adapter, summary.operation)) · \(ToolText.transport(summary.transport))")
            if let digest = summary.resultDigest {
                Text("Kết quả SHA-256 \(ToolText.short(digest))…")
                    .monospaced()
                    .textSelection(.enabled)
                    .help(digest)
            }
            if summary.state == "unknown" {
                Text("Không có lần chạy lại. Muốn tra cứu mới thì chạy lại run và duyệt yêu cầu mới.")
            }
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
    }

    @ViewBuilder
    private var footer: some View {
        if let pending {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                Label(pending.problem ?? "Đang gửi quyết định…",
                      systemImage: pending.problem == nil ? "arrow.up.circle" : "questionmark.circle")
                    .foregroundStyle((pending.problem == nil ? Tone.active : Tone.attention).text)
                Spacer()
                if pending.problem != nil {
                    Button("Bỏ lần gửi này") { Task { await model.discardPendingTool() } }
                    Button(pending.decision == .allowOnce ? "Gửi lại: cho phép một lần" : "Gửi lại: từ chối") {
                        decide(pending.decision)
                    }
                    .disabled(submitting || !model.canSendCommands)
                }
            }
            .font(.callout)
        } else {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text(paused
                     ? "Run đang tạm dừng. Tiếp tục run rồi quyết định."
                     : "Core chạy công cụ đúng một lần trong sandbox: không mạng, không ghi tệp, không có biến môi trường. Kết quả là văn bản không tin cậy và chỉ giúp Lead lập kế hoạch. Bạn vẫn duyệt kế hoạch riêng.")
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                // No default button: the person must choose one explicitly.
                HStack(spacing: Metrics.md) {
                    Spacer()
                    Button("Từ chối") { decide(.deny) }
                    Button("Cho phép một lần") { decide(.allowOnce) }
                }
                .disabled(!decidable)
            }
            .font(.callout)
        }
    }

    private func decide(_ decision: CoreIPC.ToolDecision) {
        submitting = true
        Task {
            await model.decideTool(summary, decision: decision)
            submitting = false
        }
    }

    private var stateTitle: String {
        live ? "Đang chờ bạn quyết định" : ToolText.state(summary.state).capitalizedFirst
    }

    private var stateSymbol: String {
        switch summary.state {
        case "succeeded": "checkmark.circle"
        case "denied", "expired", "cancelled": "xmark.circle"
        case "failed", "unknown": "exclamationmark.triangle"
        case "allowed", "running": "gearshape"
        default: "magnifyingglass"
        }
    }

    private var stateTone: Tone {
        switch summary.state {
        case "succeeded": .evidence
        case "failed", "unknown": .error
        case "allowed", "running": .active
        case "pending": live ? .attention : .neutral
        default: .neutral
        }
    }
}

/// Everything the decision binds: adapter identity, exact arguments, files and digests.
struct ToolPreviewFacts: View {
    let preview: CoreIPC.ToolRequest

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Metrics.md, verticalSpacing: Metrics.xs) {
            row("Công cụ", ToolText.name(preview.adapter, preview.operation))
            row("Cách gọi", ToolText.transport(preview.transport))
            row("Quyền", preview.access == "read_only" ? "Chỉ đọc" : preview.access)
            row("Giới hạn", "\(preview.timeoutMs / 1000) giây, kể cả khởi động và tắt")
            GridRow {
                Text("Tham số").foregroundStyle(Palette.secondaryText)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(preview.arguments.keys.sorted(), id: \.self) { key in
                        Text("\(key) = \(preview.arguments[key] ?? "")").monospaced()
                    }
                }
            }
            GridRow {
                Text("Tệp gửi đi").foregroundStyle(Palette.secondaryText)
                VStack(alignment: .leading, spacing: 2) {
                    if preview.inputs.isEmpty { Text("Không có tệp nào") }
                    ForEach(preview.inputs, id: \.self) { Text($0).monospaced() }
                }
            }
            row("SHA-256 tệp chạy", preview.sha256, mono: true)
            row("Mã băm đầu vào", preview.inputDigest, mono: true)
            row("Mã băm yêu cầu", preview.requestDigest, mono: true)
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    private func row(_ title: String, _ value: String, mono: Bool = false) -> some View {
        GridRow {
            Text(title).foregroundStyle(Palette.secondaryText)
            Text(value)
                .monospaced(mono)
                .lineLimit(mono ? 2 : nil)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Local tools for the displayed run: registry trust, adapters, passive declarations and the plan's sources.
struct LocalToolsSection: View {
    let model: AppModel

    var body: some View {
        if let tools = model.desktop?.tools {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Công cụ cục bộ").bold()
                Text(summary(tools)).font(.callout).foregroundStyle(Palette.secondaryText)
                if model.desktop?.gate?.isTool == true {
                    Label("Lead đang chờ bạn cho phép hoặc từ chối một lần tra cứu. Quyết định nằm trong hội thoại AI Lead.",
                          systemImage: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(Tone.attention.text)
                }
                Text(ToolText.registry(tools.registry)).font(.callout).foregroundStyle(Palette.secondaryText)
                ForEach(tools.adapters) { adapter in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ToolText.name(adapter.adapter, adapter.operation))
                        Text(adapterLine(adapter))
                            .foregroundStyle(adapter.state == "trusted" ? Palette.secondaryText : Tone.attention.text)
                    }
                    .font(.callout)
                }
                if let discovered = tools.discovered, !(discovered.mcpNames + discovered.pluginNames).isEmpty {
                    Text("Dự án khai báo \(declarations(discovered)). Đây chỉ là khai báo: Core không chạy chúng và chúng không cấp quyền gì.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
                if let results = model.desktop?.plan?.toolResults, !results.isEmpty {
                    Text("Kế hoạch v\(model.desktop?.plan?.version ?? 0) dựa trên").bold().padding(.top, Metrics.xs)
                    ForEach(results) { result in
                        Text("\(result.requestId) · \(result.adapter) · kết quả \(ToolText.short(result.resultDigest))…")
                            .font(.callout)
                            .monospaced()
                            .textSelection(.enabled)
                            .help("Yêu cầu \(result.requestDigest)\nKết quả \(result.resultDigest)")
                    }
                }
            }
        }
    }

    private func summary(_ tools: CoreIPC.ToolsView) -> String {
        let used = tools.requests.count
        let left = max(0, CoreIPC.maxToolRequests - used)
        return "Run này cho Lead xin tra cứu chỉ đọc khi lập kế hoạch. Đã xin \(used) lần, còn \(left) lần. Mỗi lần cần bạn quyết định riêng; tin nhắn, lần cho phép trước hay việc duyệt kế hoạch không cấp quyền."
    }

    private func adapterLine(_ adapter: CoreIPC.ToolAdapter) -> String {
        var parts = [ToolText.adapter(adapter.state)]
        if adapter.state != "blocked" {
            parts.append(ToolText.transport(adapter.transport))
            if adapter.access == "read_only" { parts.append("chỉ đọc") }
            parts.append(adapter.eligible == true ? "Lead hiện tại được xin" : "Lead hiện tại không được xin")
        }
        if let sha = adapter.sha256 { parts.append("SHA-256 \(ToolText.short(sha))…") }
        return parts.joined(separator: " · ")
    }

    private func declarations(_ discovered: CoreIPC.ToolDiscovery) -> String {
        var parts: [String] = []
        if !discovered.mcpNames.isEmpty { parts.append("máy chủ MCP " + discovered.mcpNames.joined(separator: ", ")) }
        if !discovered.pluginNames.isEmpty { parts.append("plugin " + discovered.pluginNames.joined(separator: ", ")) }
        return parts.joined(separator: " và ")
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
