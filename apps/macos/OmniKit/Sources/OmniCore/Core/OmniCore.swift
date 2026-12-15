import Foundation

/// Common window commands for RustSession and the offline mock.
public protocol OmniCore: Sendable {
    /// Ordered events for this connection.
    var events: AsyncStream<CoreEvent> { get }

    func openProject(at url: URL) async throws
    func createRun(goal: String, presetID: String, mode: RunMode) async throws -> String
    func approvePlan(runID: String) async throws
    func requestPlanChange(runID: String, note: String) async throws
    func retryTask(taskID: String, model: String, from start: RetryStart) async throws
    func cancelTask(taskID: String) async throws
    func stopTurn(taskID: String) async throws
    func sendCorrection(taskID: String, findingIDs: [String], note: String) async throws
    func acceptProposal(taskID: String) async throws
    func rejectProposal(taskID: String) async throws
    func exportPatch(runID: String, to url: URL) async throws
    func sendLeadMessage(runID: String, text: String) async throws
    func updatePermissions(presetID: String, changes: [PermissionChange]) async throws
}
