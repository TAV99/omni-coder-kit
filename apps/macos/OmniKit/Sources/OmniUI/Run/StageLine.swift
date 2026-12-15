import OmniCore
import SwiftUI

/// Signature stage track: 7 pt dots for agent stages, a person glyph at the three human stops.
public struct StageLine: View {
    let progress: StageProgress

    public init(current: Stage) {
        progress = StageProgress(current: current)
    }

    public var body: some View {
        HStack(spacing: Metrics.md) {
            HStack(spacing: Metrics.sm) {
                ForEach(progress.marks, id: \.stage) { mark in
                    markView(mark)
                }
            }
            Text("\(Text(progress.current.title).bold().foregroundStyle(Palette.blueText)) \(Text("· \(progress.summary)").foregroundStyle(Palette.secondaryText))")
        }
        .font(.callout)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progress.accessibilityLabel)
    }

    @ViewBuilder
    private func markView(_ mark: StageProgress.Mark) -> some View {
        let color: Color = switch mark.state {
        case .done: .green
        case .current: .blue
        case .todo: Palette.stageTodo
        }
        if mark.isHumanStop {
            Image(systemName: "person.fill").font(.system(size: 11)).foregroundStyle(color)
        } else {
            Circle().fill(color).frame(width: 7, height: 7)
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: 12) {
        StageLine(current: .plan)
        StageLine(current: .cook)
        StageLine(current: .ship)
    }
    .padding()
}
