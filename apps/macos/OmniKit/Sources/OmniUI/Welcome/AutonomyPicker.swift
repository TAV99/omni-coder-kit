import OmniCore
import SwiftUI

/// "Mức tự chủ" and what it changes, in one sentence. The choice is saved for the project as it is made.
struct AutonomyPicker: View {
    @Binding var autonomy: CoreIPC.Autonomy?
    let support: WorkerSupport
    /// Whether this run may change its graph at all, which only one profile acts on.
    let replans: Bool
    let project: String
    /// The hand-over card writes its row labels small and grey. A form keeps its own style.
    var isInCard = false

    /// Hidden from a Core without profiles, unless a repeated run already carries one.
    static func isShown(_ autonomy: CoreIPC.Autonomy?, support: WorkerSupport) -> Bool {
        !support.autonomy.isEmpty || autonomy != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Picker(selection: Binding { autonomy } set: { choice in
                autonomy = choice
                AutonomyDefault.save(choice, project: project)
            }) {
                Text(AutonomyText.none).tag(CoreIPC.Autonomy?.none)
                ForEach(choices, id: \.self) { Text(AutonomyText.name($0)).tag(Optional($0)) }
            } label: {
                if isInCard {
                    Text(AutonomyText.title).font(.callout).foregroundStyle(Palette.secondaryText)
                } else {
                    Text(AutonomyText.title)
                }
            }
            if let autonomy, !support.autonomy.contains(autonomy) {
                Text(AutonomyText.unsupported(autonomy)).font(.callout).foregroundStyle(Tone.error.text)
            } else {
                Text("\(AutonomyText.detail(autonomy, replans: replans)) \(AutonomyText.always)")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var choices: [CoreIPC.Autonomy] {
        CoreIPC.Autonomy.allCases.filter { support.autonomy.contains($0) || $0 == autonomy }
    }
}
