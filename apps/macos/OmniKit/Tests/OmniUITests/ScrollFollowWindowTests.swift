import AppKit
import SwiftUI
import Testing
@testable import OmniUI

/// The real scroll view, laid out like the conversation: rows, the text being written, the card under it.
@MainActor struct ScrollFollowWindowTests {
    @Observable final class Talk {
        var rows = 12
        var live = ""
        var isLive = false
        var saved: String?
        var earlier: String?
    }

    struct Thread: View {
        let talk: Talk
        @State private var follow = ScrollFollow()
        @State private var position = ScrollPosition()

        var body: some View {
            ScrollViewReader { _ in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let earlier = talk.earlier { ReplyText(text: earlier) }
                        ForEach(0..<talk.rows, id: \.self) { Text("Tin nhắn \($0)").frame(height: 40).id($0) }
                        if talk.isLive { ReplyText(text: talk.live) } else if let saved = talk.saved { ReplyText(text: saved) }
                        Color.gray.frame(height: 24)
                    }
                    .padding(.vertical, 14)
                }
                .defaultScrollAnchor(.bottom)
                .followsEnd($follow, position: $position, isLive: talk.isLive)
                .onChange(of: talk.rows) { _, _ in
                    follow.restart()
                    withAnimation { position.scrollTo(edge: .bottom) }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.black.frame(height: 80) }
            }
        }
    }

    private func settle(_ window: NSWindow, _ seconds: Double = 0.1) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .seconds(seconds))
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
    }

    /// Points hidden under the visible part.
    private func below(_ scroll: NSScrollView) -> CGFloat {
        (scroll.documentView?.frame.height ?? 0) + scroll.contentInsets.bottom - scroll.contentView.bounds.maxY
    }

    @Test func aGrowingReplyStaysInViewUntilThePersonScrollsUp() async throws {
        let talk = Talk()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Thread(talk: talk))
        window.orderBack(nil)
        defer { window.close() }
        try await settle(window, 0.4)
        let content = try #require(window.contentView)
        let scroll = try #require(scrollView(in: content))
        #expect(below(scroll) <= ScrollFollow.nearEnd)

        // A new message, then text that arrives in pieces.
        talk.isLive = true
        talk.rows += 1
        for line in 0..<25 {
            talk.live += "Dòng \(line) của câu trả lời đang viết.\n"
            try await settle(window)
        }
        try await settle(window, 0.4)
        #expect(below(scroll) <= ScrollFollow.nearEnd, "hidden: \(below(scroll))")

        // Reading further up is left alone.
        let place = scroll.contentView.bounds.origin.y - 250
        scroll.contentView.scroll(to: .init(x: 0, y: place))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(window, 0.3)
        for _ in 0..<8 {
            talk.live += "Thêm một dòng nữa.\n"
            try await settle(window)
        }
        #expect(abs(scroll.contentView.bounds.origin.y - place) < 30, "moved to \(scroll.contentView.bounds.origin.y) from \(place)")

        // Back at the end it follows again.
        scroll.contentView.scroll(to: .init(x: 0, y: scroll.contentView.bounds.origin.y + below(scroll)))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(window, 0.3)
        for _ in 0..<8 {
            talk.live += "Và thêm nữa.\n"
            try await settle(window)
        }
        #expect(below(scroll) <= ScrollFollow.nearEnd, "hidden: \(below(scroll))")
    }

    // In a lazy list the page's height jumped by thousands of points with each piece of text, and once the page
    // stopped following in the middle of the reply (K3b screen check, 2026-12-25).
    @Test func aReplyThatGrowsVeryLongStaysInView() async throws {
        let talk = Talk()
        // Another long reply above it, out of view.
        talk.earlier = (0..<560).map { "Đoạn \($0). Giỏ hàng giữ danh sách sản phẩm và số lượng, tính lại tổng sau mỗi thay đổi, và báo lỗi rõ ràng." }.joined(separator: "\n\n")
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Thread(talk: talk))
        window.orderBack(nil)
        defer { window.close() }
        try await settle(window, 0.4)
        let content = try #require(window.contentView)
        let scroll = try #require(scrollView(in: content))
        talk.isLive = true
        talk.rows += 1
        var lost: [String] = [], height: CGFloat = 0
        for part in 0..<60 {
            for line in 0..<3 { talk.live += "Đoạn \(part * 3 + line). Giỏ hàng giữ danh sách sản phẩm và số lượng, tính lại tổng sau mỗi thay đổi.\n\n" }
            try await settle(window, 0.06)
            let now = scroll.documentView?.frame.height ?? 0
            if now < height - 20 { lost.append("\(talk.live.utf8.count) B: \(Int(height)) to \(Int(now)) pt high") }
            height = now
            if part % 5 == 4, below(scroll) > 400 { lost.append("\(talk.live.utf8.count) B: \(Int(below(scroll))) pt hidden") }
        }
        try await settle(window, 0.4)
        #expect(lost.isEmpty, "\(lost)")
        #expect(below(scroll) <= ScrollFollow.nearEnd, "hidden: \(below(scroll))")

        talk.saved = talk.live
        talk.isLive = false
        try await settle(window, 0.5)
        #expect(below(scroll) <= ScrollFollow.nearEnd, "hidden after saving: \(below(scroll))")
    }
}
