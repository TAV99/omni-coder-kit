import OmniCore

/// "Đã có gì, chưa có gì": what Core has shown evidence for. Built only from events, so
/// apply, test and release stay empty until Core reports them.
public struct EvidenceChain: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var title: String
        public var detail: String
        public var hasEvidence: Bool
        /// The word shown beside the item: "Có", "Đạt", "Chưa đạt", "Chưa có".
        public var status: String
    }

    public var items: [Item]

    /// What was checked before the person decides: the review, then the tests.
    public var checks: [Item] { [items[1], items[3]] }

    public init(_ store: RunStore) {
        let drafts = store.tasks.values.sorted { $0.id < $1.id }.compactMap { task in
            task.draft.map { (task.id, $0) }
        }
        let proposal = Item(
            title: "Đề xuất",
            detail: drafts.isEmpty ? "Chưa có đề xuất." : drafts.map { id, draft in
                "\(id): \(draft.files.count) tệp, +\(draft.files.map(\.added).reduce(0, +)) −\(draft.files.map(\.removed).reduce(0, +))"
            }.joined(separator: " · "),
            hasEvidence: drafts.isEmpty == false,
            status: drafts.isEmpty ? "Chưa có" : "Có"
        )
        let reviews = store.reviews.values.sorted { $0.taskID < $1.taskID }
        let review = Item(
            title: "Review độc lập",
            detail: reviews.isEmpty ? "Chưa review." : reviews.map { review in
                let verdict = review.verdict == .pass ? "đạt" : "chưa đạt"
                let fixes = review.correctionAttempt == 0 ? "" : " sau \(review.correctionAttempt) lần sửa"
                return "\(review.taskID) \(verdict)\(fixes)"
            }.joined(separator: " · "),
            hasEvidence: reviews.isEmpty == false && reviews.allSatisfy { $0.verdict == .pass },
            status: reviews.isEmpty ? "Chưa có" : reviews.allSatisfy { $0.verdict == .pass } ? "Đạt" : "Chưa đạt"
        )
        items = [
            proposal,
            review,
            Item(title: "Áp dụng vào repo", detail: "Core hiện chỉ tạo đề xuất. Áp dụng trực tiếp cần backend riêng.", hasEvidence: false, status: "Chưa có"),
            Item(title: "Kiểm thử", detail: "Chưa có bằng chứng chạy test. Omni không ghi “đã qua” khi chưa chạy.", hasEvidence: false, status: "Chưa có"),
            Item(title: "Phát hành", detail: "Bước Ship do bạn thực hiện sau khi áp dụng và kiểm thử.", hasEvidence: false, status: "Chưa có"),
        ]
        if let desktop = store.desktop {
            let applied = desktop.status == "integrated"
            items[2] = Item(title: "Áp dụng vào repo", detail: applied ? "Core đã ghi nhận tích hợp." : "Cần xác nhận trực tiếp trong terminal.",
                            hasEvidence: applied, status: applied ? "Đã áp dụng" : "Chưa có")
            if let candidate = desktop.candidate {
                let added = candidate.files.map(\.added).reduce(0, +)
                let removed = candidate.files.map(\.removed).reduce(0, +)
                items[0] = Item(title: "Ứng viên", detail: "\(candidate.files.count) tệp, +\(added) −\(removed) · digest review \(candidate.reviewedDigest.prefix(12))",
                                hasEvidence: true, status: "Có")
            } else if desktop.candidateRejected {
                items[0] = Item(title: "Ứng viên", detail: "Bạn đã từ chối toàn bộ ứng viên.", hasEvidence: false, status: "Đã từ chối")
            }
            if let assessment = desktop.assessment {
                let passed = assessment.verdict == "APPROVE"
                let word = passed ? "Đạt" : assessment.verdict == "REJECT" ? "Từ chối" : "Chưa đạt"
                items[1] = Item(title: "Review độc lập", detail: "\(desktop.reviewer ?? "Reviewer"): \(assessment.notes)",
                                hasEvidence: passed, status: word)
            }
            if desktop.validation.tests == .skipped {
                items[3] = Item(title: "Kiểm thử", detail: desktop.facts.mode == .rehearse ? "Diễn tập không phải bằng chứng test." : "Run này không có bộ test.",
                                hasEvidence: false, status: "Không áp dụng")
            } else if let report = desktop.testReport ?? desktop.validation.report, desktop.validation.tests == .passed || desktop.testReport != nil {
                // Core's first line is the summary; the rest is raw runner output.
                let summary = report.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? report
                let suite = desktop.validation.test ?? "Bộ test"
                items[3] = Item(title: "Kiểm thử", detail: summary.hasPrefix(suite) ? summary : "\(suite): \(summary)", hasEvidence: true, status: "Đạt")
            } else if desktop.validation.tests == .failed {
                items[3] = Item(title: "Kiểm thử", detail: "Lần chạy gần nhất chưa đạt.", hasEvidence: false, status: "Chưa đạt")
            }
        }
    }
}
