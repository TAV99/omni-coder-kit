import SwiftUI

/// ⌘K: type to filter, ↑↓ to choose, ↩ to run, Esc to close.
struct PaletteView: View {
    let items: [PaletteItem]
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var isFocused: Bool

    var body: some View {
        let matches = PaletteItem.filter(items, query: query)
        VStack(spacing: 0) {
            TextField("Tìm lệnh hoặc nơi cần đến", text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .padding(Metrics.xl)
                .focused($isFocused)
                .onKeyPress(.downArrow) { move(1, in: matches); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: matches); return .handled }
                .onSubmit { run(matches) }
            Divider()
            ScrollViewReader { proxy in
                List {
                    ForEach(PaletteGroup.allCases, id: \.self) { group in
                        let rows = matches.enumerated().filter { $0.element.group == group }
                        if rows.isEmpty == false {
                            Section(group.title) {
                                ForEach(rows, id: \.element.id) { index, item in
                                    Button {
                                        selectedIndex = index
                                        run(matches)
                                    } label: {
                                        row(item, isSelected: index == selectedIndex)
                                    }
                                    .buttonStyle(.plain)
                                    .listRowSeparator(.hidden)
                                    .id(index)
                                }
                            }
                        }
                    }
                    if matches.isEmpty {
                        Text("Không có lệnh nào khớp “\(query)”.").foregroundStyle(Palette.secondaryText)
                    }
                }
                .listStyle(.plain)
                .onChange(of: selectedIndex) { _, index in proxy.scrollTo(index) }
            }
            Divider()
            HStack(spacing: Metrics.lg) {
                Text("↑↓ chọn")
                Text("↩ chạy")
                Text("Esc đóng")
                Spacer()
            }
            .font(.callout)
            .foregroundStyle(Palette.secondaryText)
            .padding(.horizontal, Metrics.xl)
            .padding(.vertical, Metrics.sm)
        }
        .frame(width: 560, height: 420)
        .onAppear { isFocused = true }
        .onChange(of: query) { selectedIndex = 0 }
        .onExitCommand { dismiss() }
    }

    private func row(_ item: PaletteItem, isSelected: Bool) -> some View {
        HStack {
            Text(item.title)
            Spacer()
            if let shortcut = item.shortcut {
                Text(shortcut).monospaced().foregroundStyle(isSelected ? .white.opacity(0.85) : Palette.secondaryText)
            }
        }
        .foregroundStyle(isSelected ? .white : .primary)
        .padding(.vertical, 4)
        .padding(.horizontal, Metrics.sm)
        .background(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
        .contentShape(.rect)
    }

    private func move(_ step: Int, in matches: [PaletteItem]) {
        guard matches.isEmpty == false else { return }
        selectedIndex = (selectedIndex + step + matches.count) % matches.count
    }

    private func run(_ matches: [PaletteItem]) {
        guard matches.indices.contains(selectedIndex) else { return }
        let item = matches[selectedIndex]
        dismiss()
        item.perform()
    }
}
