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
    }

    struct Thread: View {
        let talk: Talk
        @State private var follow = ScrollFollow()
        @State private var position = ScrollPosition()

        var body: some View {
            ScrollViewReader { _ in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(0..<talk.rows, id: \.self) { Text("Tin nhắn \($0)").frame(height: 40).id($0) }
                        if talk.isLive { Text(talk.live) }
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
}
