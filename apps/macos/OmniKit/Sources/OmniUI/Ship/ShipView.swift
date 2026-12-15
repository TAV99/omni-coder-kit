import OmniCore
import SwiftUI

/// Ship is yours: the honest evidence chain and a to-do list that never changes the evidence.
struct ShipView: View {
    let model: AppModel
    @State private var done: Set<String> = []

    private let todos = [
        "Áp dụng patch vào nhánh của bạn",
        "Chạy test của dự án",
        "Mở pull request hoặc phát hành",
    ]

    var body: some View {
        let chain = EvidenceChain(model.store)
        let accepted = model.tasks.filter { $0.state == .accepted && $0.draft != nil }.count
        let candidate = model.desktop?.candidate
        List {
            Section {
                RunHeader(model: model).runHeaderRow()
                if let ship = model.desktop?.ship, ship.state != "ready" {
                    ShipStateLabel(state: ship.state).runHeaderRow()
                }
                Text(model.desktop == nil ? "Bạn đã chấp nhận \(accepted) đề xuất · việc còn lại là của bạn"
                     : model.desktop?.status == "integrated" ? "Core đã tích hợp ứng viên này."
                     : "Bạn đã chấp nhận ứng viên (\(candidate?.files.count ?? 0) tệp). Repo chưa đổi · việc còn lại là của bạn")
                    .foregroundStyle(Palette.secondaryText)
                    .runHeaderRow()
            }
            Section {
                ForEach(chain.items, id: \.title) { EvidenceRow(item: $0) }
            } header: {
                RunSectionHeader(title: "Bằng chứng")
            }
            Section {
                ForEach(todos, id: \.self) { todo in
                    Toggle(todo, isOn: Binding {
                        done.contains(todo)
                    } set: { isOn in
                        if isOn { done.insert(todo) } else { done.remove(todo) }
                    })
                    .toggleStyle(.checkbox)
                }
            } header: {
                RunSectionHeader(title: "Việc của bạn")
            } footer: {
                Text("Danh sách nhắc việc của bạn. Đánh dấu ở đây không thay đổi phần Bằng chứng.")
                    .foregroundStyle(Palette.secondaryText)
            }
        }
        .listStyle(.inset)
    }
}
