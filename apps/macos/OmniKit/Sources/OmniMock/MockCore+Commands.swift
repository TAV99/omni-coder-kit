import Foundation
import OmniCore

extension MockCore {
    private func connectedStore() async throws -> RunStore {
        let store = await player.store
        guard store.connection.acceptsCommands else { throw CoreError.notConnected }
        return store
    }

    private func task(_ id: String, in store: RunStore) throws -> SquadTask {
        guard let task = store.tasks[id] else { throw CoreError.unknownTask(id) }
        return task
    }

    private func emit(_ payloads: CoreEvent.Payload...) async {
        for payload in payloads { await player.emit(payload) }
    }

    public func openProject(at url: URL) async throws {
        _ = try await connectedStore()
        await emit(Script.log(.omni, .run, "Mở dự án \(url.lastPathComponent)"))
    }

    public func createRun(goal: String, presetID: String, mode: RunMode) async throws -> String {
        _ = try await connectedStore()
        await emit(Script.log(.you, .run, "Run mới (\(mode.rawValue), preset \(presetID)): \(goal)"))
        await respond(Script.plan)
        return AtlasStore.runID
    }

    public func approvePlan(runID: String) async throws {
        let store = try await connectedStore()
        guard store.runs[runID]?.stage == .plan else { throw CoreError.invalidState("no plan waits for approval") }
        await respond(Script.approveStart + Script.t1Finishes)
    }

    public func requestPlanChange(runID: String, note: String) async throws {
        let store = try await connectedStore()
        guard var run = store.runs[runID], run.stage == .plan else { throw CoreError.invalidState("no plan waits for approval") }
        run.planVersion += 1
        await emit(
            Script.log(.you, .note, "Yêu cầu sửa kế hoạch", raw: note),
            Script.log(.lead, .plan, "Kế hoạch v\(run.planVersion) theo yêu cầu của bạn"),
            .runUpdated(run: run)
        )
    }

    public func retryTask(taskID: String, model: String, from start: RetryStart) async throws {
        let store = try await connectedStore()
        let task = try task(taskID, in: store)
        switch task.state {
        case .interrupted, .needsYou: break
        default: throw CoreError.invalidState("\(taskID) did not stop")
        }
        await respond(Script.retry(task, model: model, from: start))
    }

    public func cancelTask(taskID: String) async throws {
        let store = try await connectedStore()
        var task = try task(taskID, in: store)
        switch task.state {
        case .accepted, .rejected, .cancelled: throw CoreError.invalidState("\(taskID) already finished")
        default: break
        }
        task.state = .cancelled
        await emit(.taskUpdated(task: task), Script.log(.you, .approval, "Hủy \(taskID)"))
    }

    public func stopTurn(taskID: String) async throws {
        let store = try await connectedStore()
        var task = try task(taskID, in: store)
        guard task.state.isRunning else { throw CoreError.invalidState("\(taskID) is not running") }
        task.state = .interrupted(reason: "stopped by you")
        await emit(.taskUpdated(task: task), Script.log(.you, .approval, "Dừng lượt của \(taskID)"))
    }

    public func sendCorrection(taskID: String, findingIDs: [String], note: String) async throws {
        let store = try await connectedStore()
        let task = try task(taskID, in: store)
        guard task.state == .reviewFailed, let review = store.reviews[taskID], review.verdict == .fail else {
            throw CoreError.invalidState("\(taskID) has no failed review")
        }
        guard review.correctionsExhausted == false else {
            throw CoreError.invalidState("correction limit reached")
        }
        guard findingIDs.isEmpty == false else { throw CoreError.invalidState("no findings selected") }
        await respond(Script.correction(attempt: review.correctionAttempt + 1, findingIDs: findingIDs, note: note))
    }

    public func acceptProposal(taskID: String) async throws {
        let store = try await connectedStore()
        var task = try task(taskID, in: store)
        guard task.state == .reviewPassed else { throw CoreError.invalidState("\(taskID) has not passed review") }
        task.state = .accepted
        await emit(.taskUpdated(task: task), Script.log(.you, .approval, "Chấp nhận đề xuất của \(taskID) (chưa áp dụng)"))
        let after = await player.store
        if let run = store.runs.values.first, ["T1", "T2"].allSatisfy({ after.tasks[$0]?.state == .accepted }) {
            var shipping = run
            shipping.stage = .ship
            await emit(.runUpdated(run: shipping))
        }
    }

    public func rejectProposal(taskID: String) async throws {
        let store = try await connectedStore()
        var task = try task(taskID, in: store)
        switch task.state {
        case .proposed, .reviewPassed, .reviewFailed: break
        default: throw CoreError.invalidState("\(taskID) has no proposal to reject")
        }
        task.state = .rejected
        await emit(.taskUpdated(task: task), Script.log(.you, .approval, "Từ chối đề xuất của \(taskID)"))
    }

    public func exportPatch(runID: String, to url: URL) async throws {
        let store = try await connectedStore()
        let files = store.tasks.values
            .filter { $0.state == .accepted }
            .sorted { $0.id < $1.id }
            .flatMap { $0.draft?.files ?? [] }
        guard files.isEmpty == false else { throw CoreError.invalidState("no accepted proposal") }
        let patch = files.map { file in
            "diff --git a/\(file.path) b/\(file.path)\n--- a/\(file.path)\n+++ b/\(file.path)\n\(file.diff)\n"
        }.joined()
        do {
            try Data(patch.utf8).write(to: url, options: .atomic)
        } catch {
            throw CoreError.invalidState("could not write \(url.lastPathComponent)")
        }
        await emit(Script.log(.omni, .note, "Đã lưu \(url.lastPathComponent): \(files.count) tệp. Repo chưa đổi."))
    }

    public func sendLeadMessage(runID: String, text: String) async throws {
        _ = try await connectedStore()
        await emit(Script.log(.you, .note, text), Script.log(.lead, .note, "Đã nhận; sẽ xét ở lượt tiếp theo của Lead"))
    }

    public func updatePermissions(presetID: String, changes: [PermissionChange]) async throws {
        _ = try await connectedStore()
        await emit(Script.log(.you, .note, "Đổi \(changes.count) quyền trong \(presetID); áp dụng từ lượt tiếp theo"))
    }
}
