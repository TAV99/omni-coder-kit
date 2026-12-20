import OmniCore
import SwiftUI

/// Task source lives only inside the sheet. Only explicit annotations outlive it.
struct ReviewDiffButton: View {
    let model: AppModel
    var taskID: String?
    var comments: Binding<[InlineFeedback]>?
    @State private var showing = false

    var body: some View {
        Button(taskID == nil ? "So sánh thay đổi…" : "Nhận xét trên diff…", systemImage: "rectangle.split.2x1") {
            showing = true
        }
        .sheet(isPresented: $showing) {
            ReviewDiffSheet(model: model, taskID: taskID, comments: comments)
        }
        .onChange(of: model.run?.id) { showing = false }
        .onChange(of: model.desktop?.gate?.version) { showing = false }
        .onChange(of: taskID) { showing = false }
    }
}

private struct ReviewDiffSheet: View {
    enum Source: Hashable {
        case candidate, branch, turn(Int64)
    }

    let model: AppModel
    let taskID: String?
    let comments: Binding<[InlineFeedback]>?
    @Environment(\.dismiss) private var dismiss
    @State private var source: Source = .candidate
    @State private var turns: [CoreIPC.TaskWorkspace] = []
    @State private var loaded: [ReviewDiff] = []
    @State private var loadedSeq: Int64?
    @State private var problem: String?
    @State private var loading = false
    @State private var split = false
    @State private var query = ""
    @FocusState private var searching: Bool

    private var branch: String? {
        ReviewDiff.branch(model.desktop?.git, runID: model.run?.id,
                          reviewedDigest: model.desktop?.candidate?.reviewedDigest)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack {
                if taskID == nil || !turns.isEmpty {
                    Picker("Nguồn", selection: $source) {
                        if taskID == nil {
                            Text("Ứng viên đã review").tag(Source.candidate)
                            if branch != nil { Text("Nhánh đã tạo").tag(Source.branch) }
                        }
                        ForEach(turns) { item in
                            let wave = model.desktop?.completionWaves?[item.seq].map { "Đợt \($0) · " } ?? ""
                            Text("\(wave)\(item.taskId) · \(item.executor) · #\(item.seq)").tag(Source.turn(item.seq))
                        }
                    }
                }
                Picker("Bố cục", selection: $split) {
                    Text("Gộp").tag(false)
                    Text("Hai cột").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            switch source {
            case .turn:
                Text("Đề xuất riêng trước khi gộp, so với tệp đầu vào của tác vụ.")
            case .branch:
                Text(branch ?? "Nhánh không còn khớp với ứng viên.").monospaced()
            case .candidate:
                if let digest = model.desktop?.candidate?.reviewedDigest {
                    Text("Ứng viên đã gộp · \(Digest.short(digest))")
                }
            }
            HStack {
                Button("Tìm trong diff", systemImage: "magnifyingglass") { searching = true }
                    .labelStyle(.iconOnly).keyboardShortcut("f", modifiers: .command)
                TextField("Tìm theo tên tệp hoặc nội dung trong mọi tệp", text: $query)
                    .textFieldStyle(.roundedBorder).focused($searching)
                if !query.isEmpty { Button("Xóa") { query = "" } }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.attention.text) }
            if loading {
                ProgressView("Đang đọc diff từ Core…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if case .turn(let seq) = source {
                if loadedSeq == seq {
                    ReviewRows(files: loaded, query: query, split: split, seq: seq, comments: comments)
                        .id(seq)
                } else { Spacer() }
            } else if let candidate = model.desktop?.candidate, source == .candidate || branch != nil {
                ReviewRows(files: candidate.files.map { ReviewDiff(path: $0.path, patch: $0.diff) },
                           query: query, split: split)
            } else {
                Spacer()
            }
            if let comments {
                Text("Chọn số dòng để nhận xét · Đã đính kèm \(comments.wrappedValue.count) nhận xét vào yêu cầu sửa.")
            }
        }
        .padding(Metrics.inspectorPadding)
        .frame(minWidth: 680, idealWidth: 900, minHeight: 440, idealHeight: 600)
        .task {
            guard model.desktop?.canReadTaskWorkspaces == true, let run = model.run, let id = Int64(run.id) else { return }
            guard let items = await model.taskWorkspaces(runID: id)?.items else {
                problem = "Không đọc được các lần hoàn tất tác vụ."
                return
            }
            guard !Task.isCancelled else { return }
            turns = items.reversed().filter { taskID == nil || $0.taskId == taskID }
            if let latest = turns.first, taskID != nil { source = .turn(latest.seq) }
            else if taskID != nil { problem = "Tác vụ này chưa có diff riêng." }
        }
        .task(id: source) { await loadTurn() }
        .onChange(of: branch) { if branch == nil && source == .branch { source = .candidate } }
    }

    private func loadTurn() async {
        loadedSeq = nil
        loaded = []
        problem = nil
        loading = false
        guard case .turn(let seq) = source, let item = turns.first(where: { $0.seq == seq }),
              let run = model.run, let id = Int64(run.id) else { return }
        loading = true
        loadedSeq = seq
        for file in item.files where file.kind != .unchanged {
            let result = await model.taskDiff(runID: id, seq: seq, path: file.path)
            guard !Task.isCancelled else { return }
            switch result {
            case .diff(let text): loaded.append(ReviewDiff(path: file.path, patch: text))
            case .unavailable(let message): problem = "\(file.path) · \(message)"
            }
        }
        loading = false
    }
}

private struct ReviewRows: View {
    let files: [ReviewDiff]
    let query: String
    let split: Bool
    var seq: Int64?
    var comments: Binding<[InlineFeedback]>?
    @State private var anchor: Anchor?
    @State private var message = ""

    private struct Anchor: Identifiable {
        let id = UUID()
        let path: String
        let side: InlineFeedback.Side
        let line: Int
    }

    var body: some View {
        let matches = files.map { ($0.path, $0.rows(split: split, query: query)) }.filter { !$0.1.isEmpty }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(matches, id: \.0) { path, rows in
                    Section {
                        ForEach(rows.indices, id: \.self) { index in
                            let row = rows[index]
                            HStack(alignment: .top, spacing: 0) {
                                cell(row.left, path: path, side: split ? .old : nil)
                                if split {
                                    Divider()
                                    cell(row.right, path: path, side: .new)
                                }
                            }
                        }
                    } header: {
                        Text(verbatim: path).bold().textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(6).background(.regularMaterial)
                    }
                }
            }
            .font(.system(.callout, design: .monospaced))
        }
        .id(query)
        .overlay {
            if matches.isEmpty { Text(query.isEmpty ? "Không có thay đổi." : "Không tìm thấy dòng phù hợp.") }
        }
        .sheet(item: $anchor) { target in
            VStack(alignment: .leading, spacing: Metrics.md) {
                Text("\(target.path) · dòng \(target.line) (\(target.side == .old ? "cũ" : "mới"))").bold()
                TextField("Nhận xét", text: $message, axis: .vertical).lineLimit(2...6).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Hủy") { anchor = nil }.keyboardShortcut(.cancelAction)
                    Button("Đính kèm") {
                        guard let seq, let comments else { return }
                        comments.wrappedValue.append(InlineFeedback(seq: seq, path: target.path, side: target.side,
                                                                  line: target.line, comment: message))
                        anchor = nil
                    }
                    .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }.padding().frame(width: 420)
        }
    }

    private func cell(_ line: ReviewDiff.Line?, path: String, side: InlineFeedback.Side?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let line {
                if side != .new { number(line.old, path: path, side: .old) }
                if side != .old { number(line.new, path: path, side: .new) }
                Text(verbatim: line.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .background(line?.old == nil && line?.new != nil ? Palette.addedSurface :
                    line?.old != nil && line?.new == nil ? Palette.removedSurface : Color.clear)
    }

    private func number(_ n: Int?, path: String, side: InlineFeedback.Side) -> some View {
        Group {
            if let n, comments != nil {
                Button(String(n)) {
                    message = ""
                    anchor = Anchor(path: path, side: side, line: n)
                }
                .buttonStyle(.link)
                .accessibilityLabel("Nhận xét dòng \(n) \(side == .old ? "cũ" : "mới")")
            } else {
                Text(n.map(String.init) ?? "").foregroundStyle(Palette.secondaryText)
            }
        }.frame(width: 54, alignment: .trailing)
    }
}
