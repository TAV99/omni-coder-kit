import OmniCore
import SwiftUI

/// Model and effort for one CLI, chosen only from the catalog Core scanned.
/// A Core without catalogs keeps the older free-text model field.
struct CatalogModelPicker: View {
    let title: String
    let runtime: Runtime
    @Binding var model: String?
    @Binding var effort: String?
    let workspace: WorkspaceModel?

    var body: some View {
        if let workspace, workspace.client.supportsModelCatalog {
            picker(workspace)
                .task(id: runtime) { await workspace.catalog(for: runtime) }
        } else {
            LabeledContent(title) {
                TextField(title, text: Binding { model ?? "" } set: { model = $0.isEmpty ? nil : $0 },
                          prompt: Text("mặc định của CLI"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    nonisolated static func selection(_ model: String?) -> String? { (model ?? "").isEmpty ? nil : model }

    /// A saved effort the chosen model no longer lists.
    nonisolated static func unusable(_ effort: String, on option: CoreIPC.ModelOption?) -> Bool {
        !effort.isEmpty && option.map { !$0.allows(effort: effort) } == true
    }

    @ViewBuilder
    private func picker(_ workspace: WorkspaceModel) -> some View {
        let catalog = workspace.catalogs[runtime]
        let loading = workspace.catalogLoading.contains(runtime)
        let options = catalog?.models ?? []
        // Core stores the CLI default as ""; the picker's tag for it is nil.
        let chosenModel = Self.selection(model)
        let current = catalog?.option(id: chosenModel)
        let stale = chosenModel == nil || current != nil || catalog == nil ? nil : chosenModel
        LabeledContent(title) {
            HStack(spacing: 6) {
                if loading { ProgressView().controlSize(.small) }
                Picker(title, selection: Binding { chosenModel } set: { next in
                    effort = CoreIPC.ModelOption.keptEffort(effort, newModel: catalog?.option(id: next))
                    model = next
                }) {
                    Text("Mặc định của CLI").tag(String?.none)
                    if let stale { Text("“\(stale)” · không còn trong danh sách").tag(Optional(stale)) }
                    if catalog == nil, let chosenModel { Text(chosenModel).tag(Optional(chosenModel)) }
                    ForEach(options) { option in
                        Text(option.isDefault ? "\(option.label) · mặc định" : option.label).tag(Optional(option.id))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        if let stale {
            Text("“\(stale)” không còn trong danh sách của \(runtime.displayName).")
                .font(.callout).foregroundStyle(Tone.error.text)
        } else if let error = catalog.flatMap({ CLICheckText.catalogError($0.error) }), options.isEmpty {
            Text("\(error) Chỉ dùng được model mặc định của CLI. Xem Cài đặt › CLI và model.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
        if let current, current.resolvedModel != current.id, !current.resolvedModel.isEmpty {
            Text("\(current.id) → \(current.resolvedModel)").monospaced()
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
        effortPicker(current: current, stale: stale != nil)
    }

    @ViewBuilder
    private func effortPicker(current: CoreIPC.ModelOption?, stale: Bool) -> some View {
        let chosen = effort ?? ""
        let unusable = Self.unusable(chosen, on: current)
        LabeledContent("Effort") {
            if let fixed = current?.fixedEffort, !unusable {
                Text("\(fixed) · cố định theo model").foregroundStyle(Palette.secondaryText)
            } else if let current, !current.efforts.isEmpty {
                Picker("Effort", selection: Binding { effort } set: { effort = $0 }) {
                    Text(current.defaultEffort.isEmpty ? "Mặc định" : "Mặc định (\(current.defaultEffort))").tag(String?.none)
                    if !chosen.isEmpty, !current.efforts.contains(chosen) {
                        Text("“\(chosen)” · không dùng được").tag(Optional(chosen))
                    }
                    ForEach(current.efforts, id: \.self) { Text($0).tag(Optional($0)) }
                }
                .labelsHidden()
                .fixedSize()
            } else {
                Text(chosen.isEmpty ? (current == nil ? "Mặc định" : "Model này không chỉnh effort") : "“\(chosen)”")
                    .foregroundStyle(chosen.isEmpty || stale ? Palette.secondaryText : Tone.error.text)
            }
        }
        if unusable, let current {
            Text("Effort “\(chosen)” không còn trong danh sách của model “\(current.id)”.")
                .font(.callout).foregroundStyle(Tone.error.text)
        }
    }
}
