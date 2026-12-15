import Observation
import OmniMock
import OmniUI

/// The window's model and the mock behind it. The DEBUG menu restarts it with another scenario.
@Observable
@MainActor
final class MockSession {
    private(set) var model: AppModel
    private(set) var scenario: ScenarioName
    private(set) var speed: PlaybackSpeed
    /// Changes on every restart so the window rebuilds its state.
    private(set) var generation = 0
    @ObservationIgnored private var core: MockCore

    init(scenario: ScenarioName = .atlasMain, speed: PlaybackSpeed = .normal) {
        let core = MockCore(scenario: scenario, speed: speed)
        self.core = core
        self.model = AppModel(core: core)
        self.scenario = scenario
        self.speed = speed
        Task { await core.start() }
    }

    func restart(scenario: ScenarioName? = nil, speed: PlaybackSpeed? = nil) {
        let old = core
        Task { await old.finish() }
        self.scenario = scenario ?? self.scenario
        self.speed = speed ?? self.speed
        let core = MockCore(scenario: self.scenario, speed: self.speed)
        self.core = core
        model = AppModel(core: core)
        generation += 1
        Task { await core.start() }
    }
}
