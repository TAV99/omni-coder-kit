import Foundation
import Testing
@testable import OmniCore

/// U1: what a project's last accepted run lends to the next New Run sheet.
struct RunDefaultsTests {
    private let team = RunDraftTests.base

    private func scratch() throws -> UserDefaults {
        let name = "run-defaults-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        store.removePersistentDomain(forName: name)
        return store
    }

    @Test func theNextRunNeedsOnlyAGoalAndSendsTheSameJob() throws {
        let typed = RunDraft(goal: "Fix", preset: "Team", team: team, mode: .coordinate, test: "test.js")
        let saved = try #require(RunDefaults(accepted: typed, previous: nil))
        var next = saved.draft(preset: "Team", team: team)
        #expect(next.problems == ["Nhập mục tiêu."])
        next.goal = "Fix"
        #expect(next == typed)
        let project = FileManager.default.temporaryDirectory
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(next.job(key: "k", project: project)) == encoder.encode(typed.job(key: "k", project: project)))
    }

    /// Per-run choices are asked again each time; only preset, mode and test carry over.
    @Test func optionalFeaturesNeverCarryOver() throws {
        var run = RunDraft(goal: "Fix", preset: "Team", team: team, mode: .coordinate, test: " test.js ",
                           manualRecovery: true, askQuestions: true, localTools: true)
        run.structuralReplans = true
        run.leadNotes = [CoreIPC.NoteRef(id: 1, version: 1, digest: String(repeating: "a", count: 64))]
        run.executionPolicy = CoreIPC.ExecutionPolicy(workerContext: .task, workspace: .isolated)
        let saved = try #require(RunDefaults(accepted: run, previous: nil))
        #expect(saved.draft(preset: "Team", team: team) == RunDraft(preset: "Team", team: team, mode: .coordinate, test: "test.js"))
    }

    @Test func aRehearsalKeepsTheKnownTestFile() throws {
        let before = RunDefaults(preset: "Team", mode: .coordinate, test: "test.js")
        let rehearsal = RunDraft(goal: "Try", preset: "Team", team: team)
        #expect(RunDefaults(accepted: rehearsal, previous: before) == RunDefaults(preset: "Team", mode: .rehearse, test: "test.js"))
    }

    /// A repeated run uses a team snapshot, which is no preset to offer next time.
    @Test func aRepeatedRunHasNoPresetToRemember() {
        #expect(RunDefaults(accepted: RunDraft(goal: "Fix", preset: "", team: team, mode: .coordinate, test: "test.js"), previous: nil) == nil)
    }

    @Test func eachProjectKeepsItsOwnChoices() throws {
        let store = try scratch()
        #expect(RunDefaults.load(project: "/a", from: store) == nil)
        let a = RunDefaults(preset: "A", mode: .develop, test: "a.js")
        a.save(project: "/a", in: store)
        #expect(RunDefaults.load(project: "/a", from: store) == a)
        #expect(RunDefaults.load(project: "/b", from: store) == nil)
        store.set("damaged", forKey: RunDefaults.key("/a"))
        #expect(RunDefaults.load(project: "/a", from: store) == nil)
    }

    @Test func problemsInAdvancedOptionsAreToldApart() {
        var draft = RunDraft(goal: "", preset: "Team", team: team, mode: .develop, test: "test.js")
        #expect(draft.advancedProblems.isEmpty)
        draft.structuralReplans = true
        #expect(draft.advancedProblems == ["Đổi cấu trúc đồ thị chỉ có ở chế độ Điều phối."])
        #expect(draft.problems.contains("Nhập mục tiêu."))
    }
}
