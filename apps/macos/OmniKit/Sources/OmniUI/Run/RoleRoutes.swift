import OmniCore
import SwiftUI

/// The CLI that actually serves the Lead and reviewer, next to the team's original choice.
/// A switch is a fact Core recorded, not a judgment on the result.
struct RoleRouteRow: View {
    let title: String
    let route: CoreIPC.RoleRoute
    let original: CoreIPC.Agent?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Text(title).bold())  \(Text(route.name).foregroundStyle(Palette.secondaryText))")
                Spacer()
                Text("\(route.provider.displayName) · \(route.model.isEmpty ? "model mặc định" : route.model)")
                    .foregroundStyle(Palette.secondaryText)
            }
            Text(details).font(.callout).foregroundStyle(Palette.secondaryText)
        }
        .accessibilityElement(children: .combine)
    }

    private var details: String {
        var parts: [String] = []
        if route.switches > 0 {
            parts.append("đã đổi CLI \(route.switches) lần" + (original.map { ", ban đầu \($0.provider.displayName)" } ?? ""))
        } else {
            parts.append("CLI ban đầu của đội")
        }
        parts.append(route.remaining > 0 ? "còn \(route.remaining) CLI dự phòng" : "không còn CLI dự phòng")
        parts.append("lượt gần nhất: " + CoreIPC.TimelineItem.outcome(route.lastOutcome))
        return parts.joined(separator: " · ")
    }
}

/// Skills Core resolved before any model call. It records preparation, not use.
struct SkillManifestRow: View {
    let agent: String
    let skills: [String: String]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(agent).bold()
            ForEach(skills.keys.sorted(), id: \.self) { name in
                HStack {
                    Text(name).monospaced()
                    Spacer()
                    Text(Digest.short(skills[name] ?? "")).monospaced().foregroundStyle(Palette.secondaryText)
                }
                .font(.callout)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
