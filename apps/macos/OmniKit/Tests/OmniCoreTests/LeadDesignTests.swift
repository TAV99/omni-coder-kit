import Foundation
import Testing
@testable import OmniCore

struct LeadDesignTests {
    private var source: RunDraft {
        var lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex)
        lead.model = "lead-model"
        var api = CoreIPC.Agent(name: "API", role: .worker, provider: .claude, permission: .edit)
        api.scope = "api.js"
        api.model = "api-model"
        api.fallbackWorkers = ["Mobile"]
        var mobile = CoreIPC.Agent(name: "Mobile", role: .worker, provider: .codex, permission: .edit)
        mobile.scope = "mobile.js"
        mobile.model = "mobile-model"
        let review = CoreIPC.Agent(name: "Review", role: .reviewer, provider: .agy)
        return RunDraft(goal: "Đăng nhập", preset: "Product", team: [lead, api, mobile, review],
                        mode: .coordinate, test: "test.js", askQuestions: true)
    }

    private var design: LeadDesign {
        LeadDesign(approach: "Use email links.", acceptance: "Expired links fail.", workers: ["Mobile", "API"])
    }

    @Test func ordinaryDraftRefusesRostersRustCannotUse() {
        var draft = source
        draft.team.append(CoreIPC.Agent(name: "Second", role: .reviewer, provider: .codex))
        #expect(!draft.problems.isEmpty)
        draft = source
        for name in ["A", "B", "C"] {
            draft.team.append(CoreIPC.Agent(name: name, role: .worker, provider: .claude))
        }
        #expect(!draft.problems.isEmpty)
        draft = source
        draft.goal = "invalid\0goal"
        #expect(!draft.problems.isEmpty)
    }

    @Test func onlyReviewedContentReachesTheInteractiveJob() throws {
        let original = source
        let preview = try original.planningDraft(for: design)
        let job = try preview.job(key: "preview", project: FileManager.default.temporaryDirectory)
        #expect(job.goal == "Đăng nhập\n\nThiết kế\nUse email links.\n\nTiêu chí nghiệm thu\nExpired links fail.")
        #expect(job.team == original.team)
        #expect(job.interactive == true && job.interactiveQuestions == true)
        #expect(job.coordinated && !job.allowPaid && job.test == "test.js")
        #expect(job.localTools == nil && job.structuralReplans == nil)
        #expect(original.goal == "Đăng nhập")
    }

    @Test func excludingAWorkerAlsoRemovesItsFallbackRoute() throws {
        var selection = design
        selection.workers = ["API"]
        let preview = try source.planningDraft(for: selection)
        #expect(preview.team.map(\.name) == ["Lead", "API", "Review"])
        #expect(preview.team[1].fallbackWorkers?.isEmpty != false)
        #expect(preview.team[1].model == "api-model")
        #expect(preview.team[1].scope == "api.js")
        #expect(source.team[1].fallbackWorkers == ["Mobile"])
    }

    @Test func noHiddenEscalationOrBrokenSharedGrant() {
        var draft = source
        draft.mode = .rehearse
        #expect(throws: LeadDesign.Issue.requiresCoordination) { try draft.planningDraft(for: design) }
        draft = source
        for index in [1, 2] {
            draft.team[index].sharedFiles = ["types.js"]
            draft.team[index].editFiles = ["types.js"]
        }
        var selection = design
        selection.workers = ["API"]
        #expect(throws: LeadDesign.Issue.self) { try draft.planningDraft(for: selection) }
    }

    @Test func unresolvedOrIncompleteDesignCannotBecomeAJob() {
        var input = design
        input.openQuestions = ["How long is a link valid?"]
        #expect(throws: LeadDesign.Issue.openQuestions) { try source.planningDraft(for: input) }
        input = design
        input.approach = " \n"
        #expect(throws: LeadDesign.Issue.incomplete) { try source.planningDraft(for: input) }
        input = design
        input.acceptance = ""
        #expect(throws: LeadDesign.Issue.incomplete) { try source.planningDraft(for: input) }
        input = design
        input.acceptance = String(repeating: "ở", count: 3000)
        #expect(throws: LeadDesign.Issue.self) { try source.planningDraft(for: input) }
        var draft = source
        draft.goal = ""
        #expect(throws: LeadDesign.Issue.incomplete) { try draft.planningDraft(for: design) }
    }

    @Test func onlyDistinctConfiguredWorkersCanBeSelected() {
        for names in [[], ["API", "API"], ["Lead"], ["Review"], ["Unknown"], ["api"]] {
            var selection = design
            selection.workers = names
            #expect(throws: LeadDesign.Issue.invalidWorkers) { try source.planningDraft(for: selection) }
        }
    }
}

/// Run with a private P15 service. All provider executables are compiled doubles.
struct RustLeadDesignTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func clarificationApprovalAndHandoffUseTheExistingCoreProtocol() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        do {
            let configured = RunDraft(goal: "p08-multiple", preset: "Demo", team: f.team,
                                      mode: .coordinate, test: "test.js", askQuestions: true)
            let input = LeadDesign(approach: "Separate modules.", acceptance: "The sum is 3.",
                                   workers: ["Backend", "Frontend"])
            let draft = try configured.planningDraft(for: input)
            let job = try draft.job(key: "design", project: f.project)
            let id = try await f.start(client, job)
            let replay = try await client.start(job)
            #expect(replay.replayed && replay.id == id)
            let q = try await f.gate(client, id, "clarification")
            let answers = [CoreIPC.QuestionAnswer(id: "methods", selected: ["apple", "email"])]
            _ = try await client.answerQuestions(id, questionId: "q1", version: q.version,
                                                  key: "methods", answers: answers)
            _ = try await f.gate(client, id, "plan")
            let before = try await f.events(client, id)
            #expect(P15Fixture.count(before, "task_started") == 0)
            #expect(f.launches(".claude") == 0 && f.launches(".gemini") == 0)
            try await f.approve(client, id)
            _ = try await f.status(client, id, "awaiting_human")
            let cards = try await client.allAgents(id).cards
            let a = try #require(cards.first { $0.cardId == "worker:a" })
            let b = try #require(cards.first { $0.cardId == "worker:b" })
            #expect(a.attempts.count == 1)
            #expect(b.owner == "Frontend" && b.executor == "Backend")
            #expect(b.attempts.map(\.provider) == ["agy", "claude"])
            await f.stop()
        } catch {
            await f.stop()
            throw error
        }
    }
}
