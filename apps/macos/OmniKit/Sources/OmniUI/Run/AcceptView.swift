import OmniCore
import SwiftUI

/// Accept: what exists and what does not, and the reviewer's findings.
struct AcceptView: View {
    let model: AppModel

    var body: some View {
        let chain = EvidenceChain(model.store)
        let reviews = model.store.reviews.values.sorted { $0.taskID < $1.taskID }
        let findings = reviews.flatMap { review in review.findings.map { (review, $0) } }
        List {
            Section {
                RunHeader(model: model).runHeaderRow()
                Text(lead).foregroundStyle(Palette.secondaryText).runHeaderRow()
            }
            if let text = model.store.desktop?.textResult {
                Section { Text(text).textSelection(.enabled) }
            }
            Section {
                ForEach(chain.items, id: \.title) { EvidenceRow(item: $0) }
            } header: {
                RunSectionHeader(title: "Đã có gì, chưa có gì")
            }
            Section {
                if findings.isEmpty {
                    Text("Không còn mục nào.").foregroundStyle(Palette.secondaryText)
                }
                ForEach(findings, id: \.1.id) { review, finding in
                    FindingRow(finding: finding, review: review)
                }
            } header: {
                RunSectionHeader(title: "Kết quả review", detail: findings.isEmpty ? nil : String(findings.count))
            }
        }
        .listStyle(.inset)
    }

    private var lead: String {
        if model.store.desktop?.textResult != nil { return "Kết quả dạng văn bản. Run này không tạo patch." }
        if model.desktop?.candidateRejected == true { return "Bạn đã từ chối toàn bộ ứng viên." }
        if let desktop = model.desktop, desktop.candidate == nil, desktop.problem != nil { return "Bản xem trước không còn hợp lệ. Xem chi tiết ở bảng bên phải." }
        if model.desktop?.candidate != nil { return "\(model.desktop?.reviewer ?? "Reviewer") đã review. Ứng viên chờ bạn chấp nhận hoặc từ chối toàn bộ." }
        if model.run?.stage == .ship { return "Đã chấp nhận. Xuất patch ở bước Ship." }
        let fixes = model.store.reviews.values.map(\.correctionAttempt).max() ?? 0
        let after = fixes == 0 ? "" : " sau \(fixes) lần sửa"
        return "Review đã xong\(after). Đề xuất chờ bạn chấp nhận."
    }
}
