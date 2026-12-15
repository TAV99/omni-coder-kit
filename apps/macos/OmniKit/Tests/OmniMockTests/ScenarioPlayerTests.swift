import Foundation
import OmniCore
import Testing
@testable import OmniMock

struct ScenarioPlayerTests {
    static func note(_ text: String) -> CoreEvent.Payload {
        .log(entry: LogEntry(seq: 0, at: .distantPast, actor: .omni, kind: .note, text: text))
    }

    static let scenario = Scenario(name: "three", steps: [
        .init(after: .seconds(5), note("a")),
        .init(after: .seconds(5), note("b")),
        .init(after: .seconds(5), note("c")),
    ])

    @Test func instantPlaybackEmitsEveryStepInOrderWithIncreasingSeq() async {
        let player = ScenarioPlayer(speed: .instant)
        let events = player.events
        await player.play(Self.scenario)
        await player.finish()

        var seqs: [UInt64] = []
        for await event in events { seqs.append(event.seq) }
        #expect(seqs == [1, 2, 3])
    }

    @Test func emitContinuesTheSameSequence() async {
        let player = ScenarioPlayer(speed: .instant)
        let events = player.events
        await player.play(Self.scenario)
        await player.emit(Self.note("reply"))
        await player.finish()

        var last: UInt64 = 0
        for await event in events { last = event.seq }
        #expect(last == 4)
    }

    @Test func coreRestartStartsNumberingAgain() async {
        let player = ScenarioPlayer(speed: .instant)
        let events = player.events
        await player.emit(Self.note("a"))
        await player.emit(Self.note("b"))
        await player.emit(.coreRestarted(at: .now, interruptedTaskIDs: []))
        await player.emit(Self.note("c"))
        await player.finish()

        var seqs: [UInt64] = []
        for await event in events { seqs.append(event.seq) }
        #expect(seqs == [1, 2, 1, 2])
    }

    @Test func cancellingPlaybackStopsBeforeTheNextStep() async {
        let player = ScenarioPlayer(speed: .normal)
        let events = player.events
        let playback = Task { await player.play(Self.scenario) }
        playback.cancel()
        await playback.value
        await player.finish()

        var count = 0
        for await _ in events { count += 1 }
        #expect(count == 0)
    }

    @Test(arguments: [(PlaybackSpeed.normal, 5.0), (.fast, 0.5), (.instant, 0)])
    func speedScalesTheDelay(speed: PlaybackSpeed, seconds: Double) {
        #expect(speed.scale(.seconds(5)) == .seconds(seconds))
    }
}
