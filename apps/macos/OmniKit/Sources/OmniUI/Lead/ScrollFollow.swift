import SwiftUI

/// Whether a conversation keeps its newest line in view. It follows until the person scrolls up, and again once they
/// are back at the end.
struct ScrollFollow: Equatable {
    struct Place: Equatable {
        var offset, content, container: CGFloat

        var isAtEnd: Bool { content - container - offset <= ScrollFollow.nearEnd }
    }

    /// The space under the last line, and a little more.
    static let nearEnd = Metrics.xl * 2

    private(set) var isOn = true

    mutating func restart() { isOn = true }

    /// Returns whether the end moved away and should come back into view.
    mutating func moved(from old: Place, to new: Place) -> Bool {
        if new.isAtEnd {
            isOn = true
            return false
        }
        // A lazy list corrects its own offset whenever its height changes. Only a move back on its own is the person's.
        let isResized = new.content != old.content || new.container != old.container
        if !isResized, new.offset < old.offset - 1 { isOn = false }
        return isOn && isResized
    }
}

extension View {
    /// Keeps the end in view while `isLive`, unless the person scrolled up to read.
    func followsEnd(_ follow: Binding<ScrollFollow>, position: Binding<ScrollPosition>, isLive: Bool) -> some View {
        scrollPosition(position)
        .onScrollGeometryChange(for: ScrollFollow.Place.self) { geometry in
            .init(offset: geometry.contentOffset.y, content: geometry.contentSize.height + geometry.contentInsets.bottom,
                  container: geometry.containerSize.height)
        } action: { old, new in
            if follow.wrappedValue.moved(from: old, to: new), isLive { position.wrappedValue.scrollTo(edge: .bottom) }
        }
        // The saved reply takes the place of the live one, with its actions under it.
        .onChange(of: isLive) { _, isLive in
            if !isLive, follow.wrappedValue.isOn { position.wrappedValue.scrollTo(edge: .bottom) }
        }
    }
}
