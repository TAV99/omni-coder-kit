import OmniCore
import SwiftUI

extension ExtensionIssue {
    var title: String {
        switch self {
        case .sourceGone: "Nguồn không còn"
        case .notStarting: "Không khởi động"
        }
    }

    var detail: String {
        switch self {
        case .sourceGone: "Kho nguồn của skill không còn. Bản đã cài vẫn chạy nhưng không cập nhật được."
        case .notStarting: "Lệnh chạy thoát trước khi trả lời. Role dùng server này sẽ thiếu công cụ."
        }
    }

    /// Orange when you can still work and should decide; red when the item cannot run.
    var tone: Tone { self == .notStarting ? .error : .attention }

    var symbol: String { self == .notStarting ? "xmark.octagon" : "exclamationmark.triangle" }
}

/// An extension problem as an icon plus a word.
struct IssueLabel: View {
    let issue: ExtensionIssue

    var body: some View {
        Label {
            Text(issue.title).foregroundStyle(issue.tone.text)
        } icon: {
            Image(systemName: issue.symbol).foregroundStyle(issue.tone.mark)
        }
        .font(.callout)
    }
}
