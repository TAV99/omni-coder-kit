import OmniCore
import SwiftUI

/// One link of the evidence chain: an icon, the title and detail, and a status word.
struct EvidenceRow: View {
    let item: EvidenceChain.Item

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: symbol).foregroundStyle(tone.mark)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).fontWeight(.medium)
                Text(item.detail).font(.callout).foregroundStyle(Palette.secondaryText)
            }
            Spacer(minLength: Metrics.md)
            Text(item.status).font(.callout).foregroundStyle(tone.text)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var tone: Tone {
        if item.hasEvidence { return .evidence }
        return item.status == "Chưa đạt" ? .error : .neutral
    }

    private var symbol: String {
        if item.hasEvidence { return "checkmark.circle.fill" }
        return item.status == "Chưa đạt" ? "xmark.circle" : "circle.dashed"
    }
}

/// One reviewer finding with what became of it.
struct FindingRow: View {
    let finding: Finding
    let review: Review

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: symbol).foregroundStyle(tone.mark)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(Text(finding.severity == .mustFix ? "Phải sửa" : "Gợi ý").fontWeight(.medium)) · \(finding.title)")
                Text(finding.location ?? "Nhận xét chung").monospaced(finding.location != nil).font(.callout).foregroundStyle(Palette.secondaryText)
                if let suggestion = finding.suggestion, !suggestion.isEmpty {
                    Text(suggestion).font(.callout).foregroundStyle(Palette.secondaryText).textSelection(.enabled)
                }
            }
            Spacer(minLength: Metrics.md)
            Text(status).font(.callout).foregroundStyle(tone.text)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var isFixed: Bool { finding.severity == .mustFix && review.verdict == .pass }

    private var status: String {
        if isFixed { return review.correctionAttempt > 0 ? "Đã sửa ở Fix \(review.correctionAttempt)" : "Đã sửa" }
        return finding.severity == .mustFix ? "Phải sửa" : "Để bạn quyết"
    }

    private var tone: Tone {
        if isFixed { return .evidence }
        return finding.severity == .mustFix ? .error : .neutral
    }

    private var symbol: String {
        if isFixed { return "checkmark.circle" }
        return finding.severity == .mustFix ? "exclamationmark.circle" : "clock"
    }
}

/// A section title in run pages, styled like the task groups on Main.
struct RunSectionHeader: View {
    let title: String
    var detail: String?

    var body: some View {
        if let detail {
            Text("\(Text(title).bold().foregroundStyle(.primary))  \(Text(detail).foregroundStyle(Palette.secondaryText))")
        } else {
            Text(title).bold().foregroundStyle(.primary)
        }
    }
}

extension View {
    /// A non-selectable header row at the top of a run page.
    func runHeaderRow() -> some View {
        listRowSeparator(.hidden).selectionDisabled()
    }
}
