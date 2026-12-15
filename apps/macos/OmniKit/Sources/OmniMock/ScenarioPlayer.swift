import Foundation
import OmniCore

/// Turns scripted payloads into numbered `CoreEvent`s on one stream.
public actor ScenarioPlayer {
    public nonisolated let events: AsyncStream<CoreEvent>
    private let continuation: AsyncStream<CoreEvent>.Continuation
    private var nextSeq: UInt64 = 1
    /// Log entry ids never restart, so the UI keeps stable identities across a Core restart.
    private var nextLogID: UInt64 = 1
    /// What a real Core would know: every event this player has sent, folded in.
    public private(set) var store = RunStore()
    public var speed: PlaybackSpeed

    public init(speed: PlaybackSpeed) {
        (events, continuation) = AsyncStream.makeStream(of: CoreEvent.self)
        self.speed = speed
    }

    public func setSpeed(_ speed: PlaybackSpeed) {
        self.speed = speed
    }

    /// Plays the steps in order. Stops quietly when the calling task is cancelled.
    public func play(_ scenario: Scenario) async {
        for step in scenario.steps {
            let delay = speed.scale(step.after)
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard !Task.isCancelled else { return }
            emit(step.payload)
        }
    }

    /// Sends one event now. A Core restart numbers events again from 1.
    public func emit(_ payload: CoreEvent.Payload) {
        if case .coreRestarted = payload { nextSeq = 1 }
        var payload = payload
        let now = Date.now
        if case .log(var entry) = payload {
            entry.seq = nextLogID
            entry.at = now
            nextLogID += 1
            payload = .log(entry: entry)
        }
        let event = CoreEvent(seq: nextSeq, at: now, payload: payload)
        nextSeq += 1
        store.apply(event)
        continuation.yield(event)
    }

    /// Ends the stream.
    public func finish() {
        continuation.finish()
    }
}
