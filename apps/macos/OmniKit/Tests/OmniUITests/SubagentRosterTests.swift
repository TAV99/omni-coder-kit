import Foundation
@testable import OmniCore
import Testing
@testable import OmniUI

@MainActor
struct SubagentRosterTests {
    /// One card as `v1.agents` sends it. `attempt` is the latest attempt's JSON body, if any.
    private func card(_ id: String, role: String = "worker", task: String? = "T1", executor: String = "Worker",
                      status: String, attempt: String? = nil, first: Int64 = 1) -> String {
        let task = task.map { #""\#($0)""# } ?? "null"
        let attempts = attempt.map { "[\($0)]" } ?? "[]"
        return #"{"card_id":"\#(id)","role":"\#(role)","task_id":\#(task),"owner":"Lead","executor":"\#(executor)","status":"\#(status)","wave":null,"depends_on":[],"reused":false,"first_seq":\#(first),"attempts":\#(attempts)}"#
    }

    private func attempt(state: String, provider: String? = "claude", model: String? = "sonnet", elapsed: Int64? = nil,
                         reused: Bool = false, started: Int64 = 10, finished: Int64? = nil) -> String {
        func json(_ value: String?) -> String { value.map { #""\#($0)""# } ?? "null" }
        return #"{"workspace_attempt":1,"task_attempt":1,"executor":"Worker","state":"\#(state)","reason":null,"turn_id":null,"provider":\#(json(provider)),"model":\#(json(model)),"configured_provider":"claude","configured_model":"","elapsed_ms":\#(elapsed.map(String.init) ?? "null"),"reused":\#(reused),"started_seq":\#(started),"finished_seq":\#(finished.map(String.init) ?? "null"),"observations":[]}"#
    }

    private func deck(_ cards: [String]) throws -> AgentDeck {
        let json = #"{"id":7,"through_seq":99,"lead":"Lead","cards":[\#(cards.joined(separator: ","))],"has_more":false,"next_after":null}"#
        return AgentDeck(first: try RPC.decoder().decode(CoreIPC.AgentsPage.self, from: Data(json.utf8)))
    }

    /// Rows group by what the person should look at first: Needs you, then active, done, stopped.
    @Test func rowsGroupByState() throws {
        let deck = try deck([
            card("a", task: "T1", status: "running", first: 1),
            card("b", task: "T2", status: "completed", first: 2),
            card("c", task: "T3", status: "failed", first: 3),
            card("d", task: "T4", status: "running", first: 4),
            card("r", role: "reviewer", task: nil, executor: "Reviewer", status: "queued", first: 5),
        ])
        let sections = SubagentRoster.sections(deck: deck, waiting: ["T4"], started: { _ in nil })
        #expect(sections.map(\.group) == [.needsYou, .active, .completed, .stopped])
        #expect(sections.map { $0.rows.map(\.id) } == [["d"], ["a", "r"], ["b"], ["c"]])
        #expect(SubagentRoster.Group.active.title(count: 2) == "Đang chạy · 2")
    }

    /// Empty groups are left out, so a quiet run shows only what it has.
    @Test func emptyGroupsAreLeftOut() throws {
        let sections = SubagentRoster.sections(deck: try deck([card("b", status: "approved")]), waiting: [], started: { _ in nil })
        #expect(sections.map(\.group) == [.completed])
    }

    /// The timer ticks from the start event's time while running, shows the recorded length once
    /// settled, a dash for a reused checkpoint, and nothing when Omni cannot know.
    @Test func timingComesFromTheLatestAttempt() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let deck = try deck([
            card("run", task: "T1", status: "running", attempt: attempt(state: "running", started: 10), first: 1),
            card("lost", task: "T2", status: "running", attempt: attempt(state: "running", started: 11), first: 2),
            card("done", task: "T3", status: "completed", attempt: attempt(state: "completed", elapsed: 99_000, finished: 20), first: 3),
            card("old", task: "T4", status: "completed", attempt: attempt(state: "completed", provider: nil, model: nil, reused: true), first: 4),
            card("new", task: "T5", status: "queued", first: 5),
        ])
        let rows = SubagentRoster.sections(deck: deck, waiting: [], started: { $0 == 10 ? start : nil }).flatMap(\.rows)
        let timing = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.timing) })
        #expect(timing["run"] == .running(since: start))
        #expect(timing["lost"] == SubagentRoster.Timing.none)
        #expect(timing["done"] == .finished(99_000))
        #expect(timing["old"] == .reused)
        #expect(timing["new"] == SubagentRoster.Timing.none)
        #expect(SubagentRoster.Timing.finished(99_000).label == "1:39")
        #expect(SubagentRoster.Timing.reused.label == "—")
    }

    /// The row names the agent, its observed CLI and model, and a one-line status.
    @Test func rowShowsRouteAndStatus() throws {
        let deck = try deck([card("a", task: "T1", executor: "Worker Codex", status: "running",
                                  attempt: attempt(state: "running", provider: "codex", model: "gpt-6.1-sol"))])
        let row = try #require(SubagentRoster.sections(deck: deck, waiting: ["T1"], started: { _ in nil }).first?.rows.first)
        #expect(row.name == "Worker Codex")
        #expect(row.route == "Codex CLI · gpt-6.1-sol")
        #expect(row.subtitle == "T1 · Cần bạn trả lời")
        let reviewer = try self.deck([card("r", role: "reviewer", task: nil, executor: "Reviewer", status: "queued")])
        let reviewRow = try #require(SubagentRoster.sections(deck: reviewer, waiting: [], started: { _ in nil }).first?.rows.first)
        #expect(reviewRow.subtitle == "Review · Đang chờ")
        #expect(reviewRow.route == nil)
    }

    /// The collapsed delegation line names at most three agents.
    @Test func clusterTitleNamesAtMostThree() throws {
        let deck = try deck((1...5).map { card("c\($0)", task: "T\($0)", executor: "Worker \($0)", status: "running", first: Int64($0)) })
        #expect(SubagentRoster.clusterTitle(deck) == "Worker 1, Worker 2, Worker 3 và 2 agent khác đã cập nhật")
        let two = try self.deck([card("a", executor: "Worker", status: "running"),
                                 card("r", role: "reviewer", task: nil, executor: "Reviewer", status: "queued", first: 2)])
        #expect(SubagentRoster.clusterTitle(two) == "Worker và Reviewer đã cập nhật")
        // One agent that took over a second task is still one agent.
        let same = try self.deck([card("a", task: "T1", executor: "Backend", status: "running"),
                                  card("b", task: "T2", executor: "Backend", status: "running", first: 2)])
        #expect(SubagentRoster.clusterTitle(same) == "Backend đã cập nhật")
    }
}
