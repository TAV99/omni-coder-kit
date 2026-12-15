import OmniCore
import SwiftUI

/// A task state as an SF Symbol plus a word, colored by meaning.
public struct StatusLabel: View {
    let state: TaskState
    @Environment(\.frozenAt) private var frozenAt

    public init(_ state: TaskState) {
        self.state = state
    }

    public var body: some View {
        let status = TaskStatus(state, frozenAt: frozenAt)
        Label {
            Text(status.title).foregroundStyle(status.tone.text)
        } icon: {
            Image(systemName: status.symbol).foregroundStyle(status.tone.mark)
        }
        .font(.callout)
    }
}

#Preview {
    VStack(alignment: .leading) {
        StatusLabel(.running(step: "draft"))
        StatusLabel(.interrupted(reason: "503"))
        StatusLabel(.reviewPassed)
        StatusLabel(.waiting)
    }
    .padding()
}
