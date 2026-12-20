import AppKit
import OmniCore
import SwiftUI

/// The separate outcomes after review. Each one is shown only from Core's own reports.
struct HandoffSteps: View {
    let ship: CoreIPC.Ship?
    let git: CoreIPC.GitStatus?
    var github: CoreIPC.GitHubStatus? = nil
    var tracking: CoreIPC.GitHubTracking? = nil
    let integrated: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            step("Ứng viên đã chọn", done: ship?.state == "ready" || integrated)
            step("Nhánh cục bộ", done: git?.state == "committed")
            if let github {
                step("PR nháp trên GitHub", done: github.pr?.state == "verified",
                     note: github.pr?.state == "pending" ? "Chưa rõ" : nil)
            }
            if let pr = tracking?.pr?.lastSuccess, pr.state == "merged" {
                step("PR đã merge trên GitHub", done: true, note: Self.observed(tracking?.pr))
            }
            step("Checkout đã tích hợp", done: integrated)
            if let release = tracking?.release?.lastSuccess, release.state == "published" {
                step(release.prerelease == true ? "Đã phát hành (prerelease)" : "Đã phát hành", done: true,
                     note: Self.observed(tracking?.release))
            } else {
                step("Phát hành", done: false,
                     note: github?.release?.state == "verified" ? "Mới có release nháp" : "Omni không phát hành")
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    /// "theo quan sát" for a current observation, "dữ liệu cũ" when the latest refresh failed.
    static func observed(_ slot: CoreIPC.TrackingSlot?) -> String {
        slot?.failed == true ? "Dữ liệu cũ" : "Theo quan sát"
    }

    private func step(_ title: String, done: Bool, note: String? = nil) -> some View {
        HStack(spacing: 6) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Tone.evidence.text : Palette.secondaryText)
            Text(title)
            Spacer()
            Text(note ?? (done ? "Có" : "Chưa có")).foregroundStyle(Palette.secondaryText)
        }
    }
}

/// Core's Git readiness for one candidate. The app never runs Git or answers the terminal challenge.
struct GitHandoffSection: View {
    let git: CoreIPC.GitStatus?
    let problem: String?
    var offersNativeDelivery = false
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Nhánh Git cục bộ").font(.headline)
                Spacer()
                Button("Đọc lại", systemImage: "arrow.clockwise", action: refresh)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Đọc lại trạng thái Git từ Core")
            }
            if let git {
                GitStateLabel(state: git.state, recovered: git.recovered == true)
                if let head = git.head {
                    LabeledContent("HEAD hiện tại") { Text(Digest.short(head)).monospaced() }
                }
                if let branch = git.branch {
                    LabeledContent(git.state == "committed" || git.state == "branch_changed" ? "Nhánh" : "Nhánh đề xuất") {
                        Text(branch).monospaced().lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                }
                if let commit = git.commit {
                    LabeledContent("Commit") { Text(Digest.short(commit)).monospaced().textSelection(.enabled) }
                }
                if let base = git.baseHead {
                    LabeledContent("Gốc khi tạo") { Text(Digest.short(base)).monospaced() }
                }
                if !offersNativeDelivery, let command = git.command {
                    Text(command)
                        .monospaced()
                        .font(.callout)
                        .textSelection(.enabled)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
                    Text("Tự chạy trong terminal, dùng đường dẫn omni-core của bạn. Core hiện diff và hỏi xác nhận một lần; app không chạy lệnh này. Chạy test đầy đủ trước khi chia sẻ nhánh.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
            } else if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Tone.error.text)
                    .textSelection(.enabled)
            }
        }
    }
}

/// Git readiness in words. Only "ready" offers the terminal command.
struct GitStateLabel: View {
    let state: String
    var recovered = false

    var body: some View {
        let (word, symbol, tone, note): (String, String, Tone, String?) = switch state {
        case "ready": ("Có thể tạo nhánh", "arrow.triangle.branch", .evidence,
                       "Một commit trên nhánh mới. Checkout, staging và tệp đang sửa giữ nguyên.")
        case "committed": ("Đã tạo nhánh", "checkmark.circle.fill", .evidence,
                           recovered ? "Khôi phục từ ref khớp sau khi mất biên nhận." : "Nhánh chưa được tích hợp vào checkout.")
        case "branch_changed": ("Nhánh đã đổi", "exclamationmark.triangle", .error,
                                "Nhánh đã ghi đã bị dời hoặc xóa. Kiểm tra thủ công; Core không đặt lại nhánh.")
        case "project_active": ("Dự án đang có run", "hourglass", .attention, "Chờ run kia kết thúc rồi đọc lại.")
        case "not_repository": ("Không phải repo Git", "folder", .neutral, "Vẫn có thể xuất patch.")
        case "git_unavailable": ("Không đọc được Git", "exclamationmark.triangle", .attention,
                                 "Không kiểm tra được worktree hoặc HEAD. Vẫn có thể xuất patch.")
        case "identity_required": ("Thiếu tên tác giả Git", "person.crop.circle.badge.questionmark", .attention,
                                   "Cấu hình user.name và user.email rồi đọc lại.")
        case "signing_required": ("Repo yêu cầu ký commit", "signature", .attention,
                                  "Core không ký commit. Xuất patch và commit theo quy trình ký của bạn.")
        case "base_mismatch": ("HEAD khác bản đã test", "arrow.triangle.merge", .error,
                               "Tệp đã test không khớp HEAD hiện tại. Cần chạy lại để kiểm mới.")
        case "branch_exists": ("Tên nhánh đã có", "arrow.triangle.branch", .attention,
                               "Core không ghi đè nhánh có sẵn. Xem nhánh đó trong repo.")
        case "pending_decision": ("Chờ bạn chọn ứng viên", "person.fill", .attention, nil)
        case "stale": ("Ứng viên không còn hợp lệ", "exclamationmark.triangle", .error, nil)
        case "rejected": ("Ứng viên đã bị từ chối", "xmark.circle", .neutral, nil)
        case "integrated": ("Đã tích hợp vào checkout", "checkmark.seal.fill", .evidence, nil)
        case "unavailable": ("Chưa có ứng viên", "minus.circle", .neutral, nil)
        default: (state, "questionmark.circle", .neutral, nil)
        }
        VStack(alignment: .leading, spacing: 2) {
            Label(word, systemImage: symbol).foregroundStyle(tone.text)
            if let note {
                Text(note).font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }
}

/// Core's offline PR and release copy. Shown as plain text and copied on request; never posted.
struct ShipDraftSection: View {
    let draft: CoreIPC.ShipDraft
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Bản xem trước PR và phát hành").font(.headline)
            Text("Core soạn trong máy, không gửi đi đâu. Đọc lại trước khi chia sẻ: tên tệp và mã băm có thể nhạy cảm.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
            LabeledContent("Nhánh gợi ý") {
                Text(draft.suggestedBranch).monospaced().lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            DisclosureGroup("PR nháp: \(draft.pullRequest.title)") {
                Text(draft.pullRequest.body)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("Ghi chú phát hành đề xuất") {
                Text(draft.releaseNotes)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Sao chép PR") { copy("\(draft.pullRequest.title)\n\n\(draft.pullRequest.body)", as: "PR") }
                Button("Sao chép ghi chú") { copy(draft.releaseNotes, as: "ghi chú") }
            }
            .controlSize(.small)
            if let copied {
                Label("Đã sao chép \(copied). Chưa đăng gì.", systemImage: "doc.on.clipboard").font(.callout)
            }
        }
    }

    private func copy(_ text: String, as name: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = name
    }
}

/// Local receipts of GitHub sends made at a terminal (P4). PR and release slots are independent.
/// A verified receipt is a past observation: it says nothing about merges or publication since.
struct GitHubReceiptsSection: View {
    let github: CoreIPC.GitHubStatus
    var tracking: CoreIPC.GitHubTracking? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bản nháp trên GitHub").font(.headline)
            slot("PR nháp", github.pr, tracking: tracking?.pr, kind: "pr")
            slot("Release nháp", github.release, tracking: tracking?.release, kind: "release")
            Text(tracking == nil
                 ? "Biên nhận lưu trong máy. Omni không kiểm GitHub từ app, không biết PR đã merge hay release đã phát hành chưa."
                 : "Biên nhận và quan sát lưu trong máy. App không gọi GitHub; mỗi quan sát chỉ đúng tại thời điểm của nó.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
        }
    }

    @ViewBuilder private func slot(_ title: String, _ receipt: CoreIPC.GitHubReceipt?,
                                   tracking: CoreIPC.TrackingSlot?, kind: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            if let receipt {
                GitHubStateLabel(receipt: receipt)
                LabeledContent("Repo") {
                    Text("\(receipt.repo) · \(Self.visibility(receipt.visibility))").lineLimit(1).truncationMode(.middle)
                }
                LabeledContent(receipt.isPR ? "Nhánh gốc" : "Tag") {
                    Text(receipt.reference).monospaced().lineLimit(1).truncationMode(.middle)
                }
                if receipt.isPR {
                    LabeledContent("Nhánh") {
                        Text(receipt.branch).monospaced().lineLimit(1).truncationMode(.middle)
                    }
                }
                LabeledContent("Commit") { Text(Digest.short(receipt.commit)).monospaced().textSelection(.enabled) }
                if let url = receipt.url {
                    Text(url)
                        .font(.callout)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help("Địa chỉ bản nháp đã thấy. Chọn để sao chép.")
                }
                if let command = receipt.checkCommand {
                    Text(command)
                        .monospaced()
                        .font(.callout)
                        .textSelection(.enabled)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
                    Text("Lệnh kiểm chỉ đọc. Tự chạy trong terminal; nếu khớp, Core ghi lại địa chỉ mà không gửi lại. Không khớp thì kiểm tra GitHub thủ công.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
                if receipt.state == "verified", supportsTracking {
                    TrackingView(slot: tracking, reviewedCommit: receipt.commit, receiptBase: receipt.baseHead)
                    CommandText(command: "omni-core github-refresh \(receipt.id) \(kind)")
                    Text("Lệnh làm mới đọc GitHub một lần. Tự chạy trong terminal khi cần; app không tự làm mới.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                } else if let tracking {
                    TrackingView(slot: tracking, reviewedCommit: receipt.commit, receiptBase: receipt.baseHead)
                }
            } else {
                Text("Chưa ghi nhận lần gửi nào.").font(.callout).foregroundStyle(Palette.secondaryText)
                if let tracking {
                    TrackingView(slot: tracking, reviewedCommit: nil, receiptBase: nil)
                }
            }
        }
    }

    private var supportsTracking: Bool { tracking != nil }

    static func visibility(_ value: String) -> String {
        switch value.lowercased() {
        case "public": "công khai"
        case "private": "riêng tư"
        case "internal": "nội bộ"
        default: value
        }
    }
}

struct GitHubStateLabel: View {
    let receipt: CoreIPC.GitHubReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if receipt.state == "verified" {
                Label("Đã thấy bản nháp khi gửi", systemImage: "checkmark.circle.fill").foregroundStyle(Tone.evidence.text)
                Text("Lúc \(receipt.at.formatted(date: .abbreviated, time: .shortened)). Bản nháp có thể đã đổi sau đó.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            } else if receipt.state == "pending" {
                Label("Chưa rõ kết quả", systemImage: "questionmark.circle").foregroundStyle(Tone.attention.text)
                Text("Đã gửi lúc \(receipt.at.formatted(date: .abbreviated, time: .shortened)); có thể đã tới GitHub. Core không gửi lại.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            } else {
                Label(receipt.state, systemImage: "questionmark.circle").foregroundStyle(Palette.secondaryText)
            }
        }
    }
}

/// A selectable command in a quiet box. Never executed by the app.
struct CommandText: View {
    let command: String

    var body: some View {
        Text(command)
            .monospaced()
            .font(.callout)
            .textSelection(.enabled)
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }
}

/// One cached GitHub observation (P5). CI, review, target movement and merge are kept apart.
struct TrackingView: View {
    let slot: CoreIPC.TrackingSlot?
    let reviewedCommit: String?
    let receiptBase: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let slot {
                if slot.failed {
                    Label("Làm mới gần nhất lỗi: \(CoreIPC.TimelineItem.tracking(slot.reason))", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Tone.attention.text)
                    Text("Lúc \(Self.time(slot.at)). Lỗi đọc không chứng minh bản nháp đã bị xóa hay đã phát hành.")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if let seen = slot.lastSuccess {
                    observation(seen, old: slot.failed)
                } else if slot.failed {
                    Text("Chưa có quan sát thành công nào.").font(.callout).foregroundStyle(Palette.secondaryText)
                }
            } else {
                Text("Chưa có quan sát nào sau khi gửi.").font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }

    @ViewBuilder private func observation(_ seen: CoreIPC.TrackingObservation, old: Bool) -> some View {
        Text(old ? "Dữ liệu cũ · quan sát lúc \(Self.time(seen.at))" : "Quan sát lúc \(Self.time(seen.at))")
            .font(.callout.weight(.semibold))
            .foregroundStyle(old ? Tone.attention.text : Palette.secondaryText)
        LabeledContent("Trên GitHub") {
            Text(CoreIPC.TimelineItem.remoteState(seen.state, prerelease: seen.prerelease == true))
        }
        if seen.kind == "pr" {
            if let number = seen.number {
                LabeledContent("PR") { Text("#\(number)").monospaced() }
            }
            LabeledContent("Review") { Text(CoreIPC.TimelineItem.review(seen.review)) }
            if let ci = seen.ci {
                LabeledContent("CI") {
                    Text(CoreIPC.TimelineItem.ci(ci.state)).foregroundStyle(Self.tone(ci.state).text)
                }
                Text(Self.counts(ci)).font(.callout).foregroundStyle(Palette.secondaryText)
            } else {
                LabeledContent("CI") { Text("chưa rõ") }
            }
            LabeledContent("Nhánh đích") {
                Text(seen.baseChanged == true ? "đã tiến thêm commit" : "chưa đổi so với lúc gửi")
            }
            if let merge = seen.mergeState {
                LabeledContent("Khả năng merge") { Text(Self.mergeState(merge)) }
            }
            LabeledContent("Commit đã review") { Text(Digest.short(seen.commit)).monospaced() }
            if let commit = seen.mergeCommit {
                LabeledContent("Commit merge") { Text(Digest.short(commit)).monospaced().textSelection(.enabled) }
                Text("Merge trên GitHub không phải tích hợp vào checkout trong máy.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
        } else if seen.state == "published" {
            Text(seen.prerelease == true
                 ? "Prerelease cũng là bản đã phát hành công khai trên GitHub."
                 : "Release đã phát hành trên GitHub, không do Omni phát hành.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    static func time(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    /// Only "passed" gets the evidence tone. Skipped, partial and unknown never read as passing.
    static func tone(_ state: String) -> Tone {
        switch state {
        case "passed": .evidence
        case "failed": .error
        case "pending", "partial", "skipped", "unknown": .attention
        default: .neutral
        }
    }

    static func counts(_ ci: CoreIPC.CISummary) -> String {
        var parts = ["\(ci.passed)/\(ci.total) đạt"]
        if ci.failed > 0 { parts.append("\(ci.failed) lỗi") }
        if ci.pending > 0 { parts.append("\(ci.pending) đang chạy") }
        if ci.skipped > 0 { parts.append("\(ci.skipped) bỏ qua") }
        if ci.unknown > 0 { parts.append("\(ci.unknown) chưa rõ") }
        return parts.joined(separator: " · ") + ". Chỉ tính các check GitHub trả về."
    }

    static func mergeState(_ value: String) -> String {
        switch value {
        case "behind": "chậm hơn nhánh đích"
        case "blocked": "bị chặn"
        case "clean": "không xung đột"
        case "dirty": "có xung đột"
        case "draft": "đang là nháp"
        case "has_hooks": "có hook"
        case "unstable": "check chưa ổn"
        default: "chưa rõ"
        }
    }
}
