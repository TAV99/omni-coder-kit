import AppKit
import OmniCore
import SwiftUI

/// Every event in order. Scrolling up keeps your place; new events wait below a button.
struct ActivityView: View {
    let model: AppModel
    let search: String
    @Binding var selection: UInt64?
    @State private var actor: String?
    @State private var kind: LogKind?
    @State private var reading = ReadingPosition(lastSeen: nil)
    @State private var isAtBottom = true

    private var entries: [LogEntry] {
        ActivityFilter(actor: actor, kind: kind, search: search).apply(model.store.log)
    }

    var body: some View {
        let entries = entries
        VStack(spacing: 0) {
            filterBar
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            ActivityRow(entry: entry, isSelected: selection == entry.seq) {
                                selection = entry.seq
                            }
                            .id(entry.seq)
                        }
                    }
                    .padding(.horizontal, Metrics.lg)
                    .padding(.vertical, Metrics.sm)
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 24
                } action: { _, atBottom in
                    isAtBottom = atBottom
                    if atBottom {
                        reading = ReadingPosition(lastSeen: nil)
                    } else if reading.lastSeen == nil {
                        reading = ReadingPosition(lastSeen: entries.last?.seq)
                    }
                }
                .onChange(of: entries.last?.seq) { _, last in
                    if isAtBottom, let last { proxy.scrollTo(last, anchor: .bottom) }
                }
                .onAppear {
                    if let last = entries.last?.seq { proxy.scrollTo(last, anchor: .bottom) }
                }
                .overlay(alignment: .bottom) {
                    let unread = reading.unread(in: entries)
                    if unread > 0 {
                        Button("\(unread) sự kiện mới bên dưới", systemImage: "arrow.down") {
                            if let last = entries.last?.seq { proxy.scrollTo(last, anchor: .bottom) }
                            reading = ReadingPosition(lastSeen: nil)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .keyboardShortcut(.end, modifiers: [])
                        .padding(.bottom, Metrics.xl)
                    }
                }
            }
        }
    }

    private var actors: [String] {
        ["AI Lead"] + model.tasks.map(\.role) + ["Bạn", "Omni"]
    }

    private var filterBar: some View {
        HStack(spacing: Metrics.md) {
            Picker("Ai", selection: $actor) {
                Text("Tất cả").tag(String?.none)
                ForEach(actors, id: \.self) { Text($0).tag(Optional($0)) }
            }
            .fixedSize()
            Picker("Loại", selection: $kind) {
                Text("Mọi loại").tag(LogKind?.none)
                ForEach(LogKind.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
            }
            .fixedSize()
            Spacer()
            if isAtBottom == false {
                Text("Giữ vị trí đọc. Bấm End để theo dõi trực tiếp.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            Button("Xuất log…", action: exportLog)
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.sm)
    }

    private func exportLog() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "omni-log.txt"
        let lines = entries.map { entry in
            "\(entry.at.formatted(.iso8601))\t\(entry.actor.displayName)\t\(entry.kind.title)\t\(entry.text)"
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// One event: time, who, kind, text. Errors carry an icon and the word, not only color.
struct ActivityRow: View {
    let entry: LogEntry
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                Text(entry.at, format: .dateTime.hour().minute().second())
                    .monospaced()
                    .foregroundStyle(Palette.secondaryText)
                    .frame(width: 70, alignment: .leading)
                Text(entry.actor.displayName)
                    .frame(width: 70, alignment: .leading)
                    .lineLimit(1)
                Label {
                    Text(entry.kind.title)
                } icon: {
                    if entry.kind == .error {
                        Image(systemName: "exclamationmark.octagon").foregroundStyle(.red)
                    }
                }
                .foregroundStyle(entry.kind == .error ? Tone.error.text : Palette.secondaryText)
                .frame(width: 100, alignment: .leading)
                Text(entry.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout)
            .padding(.vertical, 4)
            .padding(.horizontal, Metrics.sm)
            .contentShape(.rect)
            .background(isSelected ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}
