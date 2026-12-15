import Foundation
import OmniCore

/// An in-process stand-in for Omni Core that replays the Atlas Store story
/// and answers commands the way the real Core is specified to.
public actor MockCore: OmniCore {
    public nonisolated let events: AsyncStream<CoreEvent>
    let player: ScenarioPlayer
    let scenario: ScenarioName
    /// When false, every correction fails review again (to reach the correction limit).
    let correctionPasses: Bool
    private var playback: Task<Void, Never>?

    public init(scenario: ScenarioName, speed: PlaybackSpeed, correctionPasses: Bool = true) {
        let player = ScenarioPlayer(speed: speed)
        self.player = player
        self.events = player.events
        self.scenario = scenario
        self.correctionPasses = correctionPasses
    }

    /// Everything the mock has sent so far, folded.
    public var store: RunStore {
        get async { await player.store }
    }

    /// Plays the scenario's opening.
    public func start() {
        schedule(opening)
    }

    public func setSpeed(_ speed: PlaybackSpeed) async {
        await player.setSpeed(speed)
    }

    /// Waits until nothing is left to play.
    public func idle() async {
        while let current = playback {
            await current.value
            if playback == current { return }
        }
    }

    /// Stops playback and ends the event stream.
    public func finish() async {
        playback?.cancel()
        await player.finish()
    }

    /// Sends one event now. For tests and the DEBUG menu.
    func inject(_ payload: CoreEvent.Payload) async {
        await player.emit(payload)
    }

    /// Answers a command: the steps without a pause go out now, the rest queue behind earlier playback.
    func respond(_ steps: [Scenario.Step]) async {
        let now = steps.prefix { $0.after == .zero }
        for step in now { await player.emit(step.payload) }
        schedule(Array(steps.dropFirst(now.count)))
    }

    func schedule(_ steps: [Scenario.Step]) {
        let previous = playback
        playback = Task {
            await previous?.value
            await player.play(Scenario(name: scenario.rawValue, steps: steps))
            await advance()
        }
    }

    /// Starts the review once both workers have proposals, as Core would.
    private func advance() async {
        let store = await player.store
        guard store.tasks["T1"]?.state == .proposed,
              let t2 = store.tasks["T2"], t2.state == .proposed || t2.state == .reviewPassed,
              store.tasks["R"]?.state == .waiting
        else { return }
        let attempt = store.reviews["T1"].map { $0.correctionAttempt + 1 } ?? 0
        let passes = attempt > 0 && correctionPasses
        schedule(Script.review(passes: passes, attempt: attempt, t2: t2))
    }

    private var opening: [Scenario.Step] {
        let flash = "gemini-2.5-flash"
        let interruptedT2 = AtlasStore.t2(.interrupted(reason: "model unavailable"))
        let throughRetry = Script.plan + Script.approveStart + Script.t1Finishes
            + Script.retry(interruptedT2, model: flash, from: .draft)
        switch scenario {
        case .atlasMain:
            return Script.plan
        case .retry:
            return (Script.plan + Script.approveStart + Script.t1Finishes).immediate
        case .reviewFail:
            return throughRetry.immediate
        case .coreRestart:
            return (Script.plan + Script.approveStart).immediate + Script.coreRestart(snapshotAt: .now)
        case .offline:
            return (Script.plan + Script.approveStart).immediate + Script.offline(snapshotAt: .now) + Script.t1Finishes
        case .ship:
            let t2 = AtlasStore.t2(.proposed, attempt: 2, model: flash, draft: AtlasStore.t2Proposal)
            let story = throughRetry
                + Script.review(passes: false, attempt: 0, t2: t2)
                + Script.correction(attempt: 1, findingIDs: ["F1", "F2"], note: "")
                + Script.review(passes: true, attempt: 1, t2: t2)
            return story.immediate
        }
    }
}
