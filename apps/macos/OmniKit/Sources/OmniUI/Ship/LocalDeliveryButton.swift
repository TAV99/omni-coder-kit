import OmniCore
import SwiftUI

struct LocalDeliveryButton: View {
    let plan: CoreIPC.LocalDelivery
    let client: RustCoreClient
    let model: AppModel
    @State private var reviewing = false
    @State private var waiting = false
    @State private var message: String?

    var body: some View {
        Button(waiting ? "Đang chờ macOS xác nhận…" : "Tạo nhánh cục bộ…", systemImage: "arrow.triangle.branch") {
            reviewing = true
        }
        .disabled(waiting || !model.canSendCommands)
        .sheet(isPresented: $reviewing) {
            LocalDeliverySheet(plan: plan, cancel: { reviewing = false }, confirm: {
                reviewing = false
                request()
            })
        }
        if let message { Text(message).font(.callout).textSelection(.enabled) }
    }

    private func request() {
        guard !waiting, model.desktop?.git.flatMap(CoreIPC.LocalDelivery.init) == plan else { return }
        waiting = true
        message = nil
        Task {
            defer { waiting = false }
            do {
                let created = try await client.requestDelivery(plan)
                message = created ? "Đã tạo nhánh cục bộ." : "Đã hủy tạo nhánh."
            } catch {
                message = "Chưa xác nhận được kết quả. Đọc lại trạng thái Git trước khi thử lại. " + AppModel.message(for: error)
            }
            if model.desktop?.git?.id == plan.id { await model.refreshGit() }
        }
    }
}

struct LocalDeliverySheet: View {
    let plan: CoreIPC.LocalDelivery
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tạo nhánh từ bản đã review · #\(plan.id)").font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                field("Dự án", plan.project)
                field("HEAD", plan.head)
                field("Nhánh mới", plan.branch)
                field("Đã test", plan.testedDigest)
                field("Đã review", plan.digest)
            }.textSelection(.enabled)
            Text("Core sẽ tạo một commit không ký trên nhánh mới. Git hook sẽ không chạy. Checkout và staging giữ nguyên. Core không push hay merge. Nếu dự án yêu cầu hook hoặc chữ ký, hãy xuất patch.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Hủy", action: cancel).keyboardShortcut(.cancelAction)
                Button("Tiếp tục xác nhận trên macOS", action: confirm).buttonStyle(.borderedProminent)
            }
        }.fixedSize(horizontal: false, vertical: true).padding(24).frame(width: 620)
    }

    private func field(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(verbatim: value).font(.system(size: 11, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true).frame(width: 468, alignment: .leading)
        }
    }
}
