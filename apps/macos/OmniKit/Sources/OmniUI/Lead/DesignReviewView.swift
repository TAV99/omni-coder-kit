import OmniCore
import SwiftUI

/// Lead P3: editable shared design review (`goal`, `approach`, `acceptance`) with exact shared-goal
/// preview, UTF-8 byte counter, distinct Lead draft vs local edit actions, and digest-bound approval.
struct DesignReviewView: View {
    @Bindable var session: DiscoverySession
    let snapshot: CoreIPC.DiscoverySnapshot
    let canSendCommands: Bool

    @State private var draft = CoreIPC.DesignProposal()
    @State private var syncedDigest: String?
    @State private var hasLocalDraft = false
    @State private var writesByHand = false

    private var hasUnsavedChanges: Bool {
        if let design = snapshot.design {
            return !draft.matches(design)
        }
        return !draft.goal.isEmpty || !draft.approach.isEmpty || !draft.acceptance.isEmpty
    }

    private var isOverLimit: Bool { !draft.fitsByteLimit }
    private var canPropose: Bool { session.canProposeOrEditDesign && canSendCommands }
    private var canSaveLocal: Bool {
        session.canProposeOrEditDesign && canSendCommands && draft.isNonBlank && (hasUnsavedChanges || snapshot.design == nil)
    }
    private var canDecideCurrent: Bool {
        session.canDecideDesign && canSendCommands && !hasUnsavedChanges && snapshot.design != nil
    }

    private var historicalDecisions: [CoreIPC.DiscoveryEntry] {
        session.entries.filter { $0.op == "design_decide" }
    }

    /// Talk stays talk: the form waits until there is a design to read or the person wants to write one.
    nonisolated static func isFolded(hasDesign: Bool, editing: Bool, uncertainSend: Bool) -> Bool {
        !hasDesign && !editing && !uncertainSend
    }

    var body: some View {
        let uncertain = session.outstanding.map { isDesignOutstanding($0.payload) } ?? false
        Group {
            if Self.isFolded(hasDesign: snapshot.design != nil, editing: writesByHand || hasLocalDraft, uncertainSend: uncertain) {
                invitation
            } else {
                form
            }
        }
        .onAppear { syncFromSnapshot(force: !hasLocalDraft) }
        .onChange(of: snapshot.design?.digest) { _, _ in syncFromSnapshot(force: true) }
        .onChange(of: snapshot.version) { _, _ in
            if snapshot.design?.digest != syncedDigest {
                syncFromSnapshot(force: true)
            }
        }
    }

    private var invitation: some View {
        HStack(spacing: Metrics.md) {
            Button("Soạn bản giao việc") { Task { _ = await session.proposeDesign() } }
                .disabled(!canPropose)
                .help("Lead tổng hợp cuộc trò chuyện thành bản giao việc để bạn duyệt. Chạy 1 lượt gọi CLI Lead.")
            Button("Tự viết…") { writesByHand = true }
                .buttonStyle(.link)
                .disabled(!canPropose)
        }
    }

    private var form: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: Metrics.md) {
                header

                if let outstanding = session.outstanding, isDesignOutstanding(outstanding.payload) {
                    DiscoveryOutstandingBar(session: session, outstanding: outstanding, canSendCommands: canSendCommands)
                }

                Text("Chỉ 3 mục bên dưới (Mục tiêu, Cách tiếp cận, Tiêu chí nghiệm thu) được ghép thành mục tiêu chung gửi cho worker. Trao đổi riêng, phương án loại bỏ và ghi chú trong hội thoại không đi vào run.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: Metrics.sm) {
                    field("Mục tiêu (goal)", placeholder: "Kết quả cần đạt sau khi hoàn tất run", text: $draft.goal, lines: 2...5)
                    field("Cách tiếp cận (approach)", placeholder: "Kiến trúc, phạm vi mô-đun và ràng buộc kỹ thuật", text: $draft.approach, lines: 3...8)
                    field("Tiêu chí nghiệm thu (acceptance)", placeholder: "Điều kiện kiểm chứng và bằng chứng hoàn tất", text: $draft.acceptance, lines: 2...6)
                }
                .disabled(!session.canProposeOrEditDesign || !canSendCommands)

                sharedGoalPreview

                actionRow

                if !historicalDecisions.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: Metrics.xs) {
                        Text("Lịch sử quyết định thiết kế").font(.callout).bold()
                        ForEach(historicalDecisions) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                                Text("v\(entry.version)").monospaced().foregroundStyle(Palette.secondaryText)
                                Text(entry.designDecision.map(DesignReviewText.decision) ?? entry.op)
                                if let digest = entry.stepDigest {
                                    Text(String(digest.prefix(10)))
                                        .monospaced()
                                        .foregroundStyle(Palette.secondaryText)
                                }
                                Spacer()
                                Text(entry.at, format: .dateTime.hour().minute())
                                    .foregroundStyle(Palette.secondaryText)
                            }
                            .font(.callout)
                        }
                    }
                }
            }
            .padding(Metrics.sm)
        } label: {
            Label("Rà soát thiết kế chung", systemImage: "doc.text.magnifyingglass")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            if let design = snapshot.design {
                if snapshot.approved {
                    Label("Đã duyệt thiết kế (\(String(design.digest.prefix(10))))", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Tone.evidence.text)
                        .font(.callout.bold())
                } else {
                    Label("Bản thiết kế chờ quyết định (\(String(design.digest.prefix(10))))", systemImage: "doc.badge.clock")
                        .foregroundStyle(Tone.attention.text)
                        .font(.callout.bold())
                }
            } else {
                Text("Chưa có bản thiết kế. Nhờ Lead đề xuất hoặc tự nhập bản thiết kế cục bộ.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            Spacer()
            Text("\(draft.sharedGoalBytes)/\(CoreIPC.maxDiscoveryTextBytes) byte")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(isOverLimit ? Tone.error.text : Palette.secondaryText)
        }
    }

    private func field(_ title: String, placeholder: String, text: Binding<String>, lines: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(title).font(.callout).bold()
            TextField(placeholder, text: text, axis: .vertical)
                .lineLimit(lines)
                .textFieldStyle(.roundedBorder)
                .onChange(of: text.wrappedValue) { _, _ in hasLocalDraft = true }
        }
    }

    private var sharedGoalPreview: some View {
        DisclosureGroup("Xem chính xác mục tiêu chung worker sẽ nhận") {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                if isOverLimit {
                    Label(
                        "Mục tiêu ghép vượt giới hạn \(CoreIPC.maxDiscoveryTextBytes) byte UTF-8 (\(draft.sharedGoalBytes) byte). Nếu gửi, Core sẽ từ chối mà không tăng phiên bản.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout)
                    .foregroundStyle(Tone.error.text)
                }
                Text(draft.sharedGoal)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Metrics.sm)
                    .background(Palette.secondaryText.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
            }
            .padding(.top, Metrics.xs)
        }
        .font(.callout)
    }

    private var actionRow: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.sm) {
                Button("Nhờ Lead đề xuất thiết kế") {
                    Task { _ = await session.proposeDesign() }
                }
                .disabled(!canPropose)
                .help("Chạy 1 lượt CLI Lead để tổng hợp bản thiết kế từ hội thoại hiện tại.")

                Button("Lưu chỉnh sửa cục bộ") {
                    Task {
                        if await session.editDesign(draft) {
                            hasLocalDraft = false
                        }
                    }
                }
                .disabled(!canSaveLocal)
                .help("Lưu bản sửa cục bộ tại Core (không gọi CLI). Tạo mã băm thiết kế mới cần duyệt lại.")

                Spacer()

                if let design = snapshot.design, !snapshot.approved {
                    Button("Từ chối thiết kế", role: .destructive) {
                        Task { _ = await session.decideDesign(digest: design.digest, decision: .reject) }
                    }
                    .disabled(!canDecideCurrent)

                    Button("Duyệt thiết kế này") {
                        Task { _ = await session.decideDesign(digest: design.digest, decision: .approve) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canDecideCurrent)
                    .help(hasUnsavedChanges
                          ? "Lưu chỉnh sửa cục bộ trước khi duyệt bản thiết kế."
                          : "Duyệt đúng mã băm thiết kế này. Không tự tạo run hay gợi ý đội.")
                }
            }
            if hasUnsavedChanges && snapshot.design != nil {
                Text("Bạn có chỉnh sửa chưa lưu. Lưu chỉnh sửa cục bộ để cập nhật mã băm thiết kế trước khi duyệt hoặc từ chối.")
                    .font(.callout)
                    .foregroundStyle(Tone.attention.text)
            }
        }
    }

    private func syncFromSnapshot(force: Bool) {
        if let design = snapshot.design {
            if force || syncedDigest != design.digest {
                draft = CoreIPC.DesignProposal(from: design)
                syncedDigest = design.digest
                hasLocalDraft = false
            }
        } else if force && syncedDigest != nil {
            syncedDigest = nil
            // Keep editable fields available when a design was rejected so the user can revise.
        }
    }

    private func isDesignOutstanding(_ payload: DiscoveryOutstanding.Payload) -> Bool {
        switch payload {
        case .designPropose, .designEdit, .designDecide: true
        default: false
        }
    }
}
