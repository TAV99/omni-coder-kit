import OmniCore

/// A scripted sequence of Core events with the pause before each one.
public struct Scenario: Sendable {
    public struct Step: Sendable {
        public var after: Duration
        public var payload: CoreEvent.Payload

        public init(after: Duration, _ payload: CoreEvent.Payload) {
            self.after = after
            self.payload = payload
        }
    }

    public var name: String
    public var steps: [Step]

    public init(name: String, steps: [Step]) {
        self.name = name
        self.steps = steps
    }
}
