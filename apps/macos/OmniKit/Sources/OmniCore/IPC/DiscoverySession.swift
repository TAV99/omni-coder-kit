import Foundation
import Observation

/// Exact outstanding `v1.discovery_send` parameters whose receipt is unknown or in flight.
/// Retried only by explicit user action with the identical key, version and payload.
public struct DiscoveryOutstanding: Codable, Sendable, Equatable {
    public enum Payload: Codable, Sendable, Equatable {
        case text(String)
        case answers([CoreIPC.QuestionAnswer])
        case designPropose
        case designEdit(CoreIPC.DesignProposal)
        case designDecide(digest: String, decision: CoreIPC.DesignDecision)
        case teamPropose(preset: String, test: String, workers: [String]?, workerQuestions: Bool,
                         executionPolicy: CoreIPC.ExecutionPolicy?)
        case teamRoute(preset: String, test: String, routing: [CoreIPC.TeamRouteRule],
                       workerQuestions: Bool, executionPolicy: CoreIPC.ExecutionPolicy?)
        case designStartPlan(digest: String)
        case threadRename(title: String)
        case threadArchive(archived: Bool)
        case threadFork(atVersion: Int64, title: String)
        case threadNote(text: String)
    }

    public let project: String
    public let thread: Int64
    public let version: Int64
    public let key: String
    public let payload: Payload
    /// K3b additions, apart from `payload` so requests saved by an older app still decode.
    public var options: CoreIPC.TurnOptions?
    /// Safe Vietnamese description when the outcome is uncertain. Never includes user text.
    public var problem: String?

    public init(project: String, thread: Int64, version: Int64, key: String,
                payload: Payload, options: CoreIPC.TurnOptions? = nil, problem: String? = nil) {
        self.project = project
        self.thread = thread
        self.version = version
        self.key = key
        self.payload = payload
        self.options = options
        self.problem = problem
    }
}

/// Persists at most one uncertain discovery send per Core home and thread ID.
public struct DiscoveryKeys: Sendable {
    let store: String

    public init(home: String) { store = "omni.native.discovery." + home }

    private var all: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: store) as? [String: Data] ?? [:] }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: store) }
    }

    public func pending(for thread: Int64) -> DiscoveryOutstanding? {
        all[String(thread)].flatMap { try? JSONDecoder().decode(DiscoveryOutstanding.self, from: $0) }
    }

    public func save(_ request: DiscoveryOutstanding) {
        if let data = try? JSONEncoder().encode(request) {
            all[String(request.thread)] = data
        }
    }

    public func forget(thread: Int64) {
        all[String(thread)] = nil
    }
}

/// Project-bound pre-run discovery conversation beside the active run session (Lead P2).
/// Core owns pending state, receipts and version transitions; this session never silently
/// resubmits an uncertain send, resumes an interrupted turn, or creates a run.
@MainActor
@Observable
public final class DiscoverySession {
    /// Who the message box writes to. A team starts only on "Giao cho đội", never from a message.
    public enum Destination: Sendable { case chat, team }

    private struct SavedDraft {
        var text: String = ""
        var questionDraft = QuestionDraft()
    }

    @ObservationIgnored public private(set) var client: RustCoreClient
    public private(set) var project: String
    public private(set) var threads: [CoreIPC.DiscoveryThreadSummary] = []
    public private(set) var threadsComplete = false
    public private(set) var threadID: Int64?
    public private(set) var snapshot: CoreIPC.DiscoverySnapshot?
    /// Chronological entries deduplicated by server version.
    public private(set) var entries: [CoreIPC.DiscoveryEntry] = []
    /// Exclusive cursor for loading earlier pages (`before`). Nil when version 1 is loaded.
    public private(set) var nextBefore: Int64?
    public private(set) var lastReadVersion: Int64 = 0
    /// CLI Lead selection for opening a new discovery thread.
    public var selectedProvider: Runtime = .codex
    public var selectedModel: String = ""
    /// Empty is the CLI default. Only levels the chosen model lists are offered.
    public var selectedEffort: String = ""
    /// Always chat again after a hand-over and in every conversation that is opened.
    public var destination = Destination.chat
    /// The CLI picked for the next message, while it differs from the conversation's.
    public private(set) var pickedLead: CoreIPC.LeadRequirement?
    /// Multiline draft for the active thread. Preserved across refreshes and reconnects.
    public var draft: String = ""
    /// Typed answers for the active question group. Preserved across failed turns and reconnects.
    public var questionDraft = QuestionDraft()
    /// Exact outstanding send parameters while in flight or awaiting explicit receipt recovery.
    public private(set) var outstanding: DiscoveryOutstanding?
    /// Safe Vietnamese problem message. Never interpolates user text, replies or answers.
    public var problem: String?
    public private(set) var isOpening = false
    public private(set) var isSending = false
    public private(set) var isCancelling = false
    /// One "Giao cho đội" press is running its steps.
    public private(set) var isHandingOver = false
    public private(set) var isLoadingOlder = false
    public private(set) var isLoadingThreads = false
    /// Monotonic counter bumped when UI focus should return to the active input control.
    public private(set) var focusRecoveryToken = 0
    /// Run ID returned by the latest accepted `v1.design_start_plan` in this session.
    public private(set) var lastStartedRunID: Int64?
    /// Lead P4: child thread ID returned by the latest accepted `v1.thread_fork`.
    public private(set) var lastForkedChildID: Int64?
    /// Lead P4: project-scoped search filter and archive toggle for `v1.discovery_list`.
    public var threadSearchQuery: String = ""
    public var showArchivedThreads: Bool = false
    /// Lead P4: pinned `v1.thread_timeline` projection for the active thread.
    public private(set) var timeline: ThreadTimelineProjection?
    public private(set) var isLoadingTimeline = false
    /// K1: whether the Lead may read this project. Nil until Core answers, or when it cannot.
    public private(set) var projectRead: CoreIPC.ProjectReadSetting?
    /// K3a: what the pending turn has written so far. Nil without one, or when Core cannot tell.
    public private(set) var live: LiveTurn?
    /// Reasoning of finished turns of the open conversation, by version. Gone when it closes.
    public private(set) var thoughts: [Int64: LiveTurn.Thought] = [:]

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Nil keys the draft of a conversation that is not started yet.
    @ObservationIgnored private var savedDrafts: [Int64?: SavedDraft] = [:]
    @ObservationIgnored private var activeQuestionsSignature: [CoreIPC.Question]?
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let previewInterval: Duration = .milliseconds(100)
    /// Enough for the longest reply Core keeps.
    private static let maxPreviewReads = 9
    /// The saved turn is still read this often while its preview is followed, for the files Core read.
    @ObservationIgnored private let savedReadInterval: Duration = .seconds(1)

    public init(client: RustCoreClient, project: String, pollInterval: Duration = .milliseconds(200)) {
        self.client = client
        self.project = project
        self.pollInterval = pollInterval
    }

    deinit {
        pollTask?.cancel()
    }

    private var keys: DiscoveryKeys { DiscoveryKeys(home: client.home.standardizedFileURL.path) }

    // MARK: Derived state

    public var supportsDiscovery: Bool { client.supportsDiscovery }
    public var supportsThreadLibrary: Bool { client.supportsThreadLibrary }
    public var supportsProviderRegistry: Bool { client.supportsProviderRegistry }
    public var supportsTeamRoute: Bool { client.supportsTeamRoute }
    public var supportsWorkerQuestions: Bool { client.supportsWorkerQuestions }
    public var supportsProjectRead: Bool { client.supportsProjectRead }
    public var supportsDirectChat: Bool { client.supportsDirectChat }
    public var supportsLeadChange: Bool { client.supportsLeadChange }
    public var supportsThreadNote: Bool { client.supportsThreadNote }
    public var supportsReadScopes: Bool { client.supportsReadScopes }
    public var supportsTeamLeadChoice: Bool { client.supportsTeamLeadChoice }
    /// Core can answer directly and take a message straight to a team, so the box can offer both.
    public var offersDestination: Bool { client.supportsDirectChat && client.supportsTeamLeadChoice && client.supportsDesignReview }
    public var isPending: Bool { snapshot?.pending == true }

    /// The CLI the next message goes to.
    public var nextLead: CoreIPC.LeadRequirement { pickedLead ?? snapshot?.leadRequirement ?? selectedLead }

    /// Picks the CLI for the next message. Nothing runs, and picking the conversation's own CLI undoes it.
    public func pick(_ lead: CoreIPC.LeadRequirement) {
        guard let snapshot else { use(lead); return }
        guard client.supportsLeadChange else { return }
        pickedLead = lead == snapshot.leadRequirement ? nil : lead
    }

    /// The first message to another CLI: it knows the talk only from what Core sends along.
    public var bringsInAnotherCLI: Bool {
        guard let pickedLead, let snapshot else { return false }
        return snapshot.hasChat && pickedLead.provider != snapshot.provider
    }
    public var activeQuestions: [CoreIPC.Question]? {
        guard let q = snapshot?.questions, !q.isEmpty else { return nil }
        return q
    }

    /// Unknown states, archived threads, revision 256+, or missing send capability are read-only.
    public var isReadOnly: Bool {
        guard client.supportsDiscoverySend else { return true }
        if entries.contains(where: \.isUnknownState) { return true }
        guard let snapshot else { return false }
        return snapshot.isReadOnly
    }

    public var canSendText: Bool {
        guard let snapshot, client.supportsDiscoverySend else { return false }
        return !snapshot.pending && !snapshot.hasPendingQuestions && !isReadOnly
            && outstanding == nil && !isSending
    }

    /// No conversation is open, so the next message starts one.
    public var canStartConversation: Bool {
        threadID == nil && client.supportsDiscoveryOpen && client.supportsDiscoverySend && !isOpening && !isSending
    }

    /// The entries that are part of the talk. Naming, archiving, forking and the note are bookkeeping.
    public var talk: [CoreIPC.DiscoveryEntry] {
        entries.filter { !["thread_rename", "thread_archive", "thread_fork", "thread_note"].contains($0.op) }
    }

    public var canAnswerQuestions: Bool {
        guard let snapshot, client.supportsDiscoverySend else { return false }
        return !snapshot.pending && snapshot.hasPendingQuestions && !isReadOnly
            && outstanding == nil && !isSending
    }

    public var canCancelPending: Bool {
        guard let snapshot, client.supportsDiscoveryCancel else { return false }
        return snapshot.pending && !isCancelling
    }

    public var hasOlder: Bool { nextBefore != nil }

    /// P3 handoff is available only when the thread is settled, has completed chat,
    /// has zero pending questions, is writable and has no uncertain outstanding request.
    public var handoffForP3: CoreIPC.DiscoveryHandoff? {
        guard outstanding == nil, !isSending, !isReadOnly else { return nil }
        return snapshot?.handoff
    }

    public var canProposeOrEditDesign: Bool {
        handoffForP3 != nil && client.supportsDesignReview
    }

    public var canDecideDesign: Bool {
        guard let snapshot, client.supportsDesignDecide else { return false }
        return !snapshot.pending && !snapshot.approved && snapshot.design != nil
            && !isReadOnly && outstanding == nil && !isSending
    }

    public var canAssembleTeam: Bool {
        guard let snapshot, client.supportsTeamPropose else { return false }
        return !snapshot.pending && snapshot.approved && snapshot.runId == nil
            && !isReadOnly && outstanding == nil && !isSending
    }

    public var canStartPlan: Bool {
        guard let snapshot, client.supportsDesignStartPlan else { return false }
        return !snapshot.pending && snapshot.approved && snapshot.assembly != nil && snapshot.runId == nil
            && !isReadOnly && outstanding == nil && !isSending
    }

    // MARK: Project, thread and reconnect lifecycle

    /// Replaces the project directory. Invalidates in-flight replies for the previous project.
    public func setProject(_ canonicalProject: String) {
        guard canonicalProject != project else { return }
        generation += 1
        stopPolling()
        project = canonicalProject
        threads = []
        threadsComplete = false
        threadID = nil
        snapshot = nil
        entries = []
        nextBefore = nil
        lastReadVersion = 0
        draft = ""
        questionDraft = QuestionDraft()
        activeQuestionsSignature = nil
        savedDrafts = [:]
        destination = .chat
        pickedLead = nil
        outstanding = nil
        problem = nil
        lastStartedRunID = nil
        lastForkedChildID = nil
        timeline = nil
        isLoadingTimeline = false
        projectRead = nil
        live = nil
        thoughts = [:]
        isOpening = false
        isSending = false
        isCancelling = false
        isLoadingOlder = false
        isLoadingThreads = false
    }

    /// Reconnects to a fresh client while keeping the open thread, drafts and uncertain receipt state.
    public func reconnect(client newClient: RustCoreClient) async {
        client = newClient
        problem = nil
        if let id = threadID, outstanding == nil, let saved = keys.pending(for: id), saved.project == project {
            var restored = saved
            restored.problem = restored.problem ?? Self.uncertainMessage
            outstanding = restored
        }
        await loadThreads(reset: true)
        await loadProjectRead()
        if threadID != nil {
            _ = await refresh()
        }
    }

    // MARK: Reading the project (K1)

    /// Reads the person's saved answer. A Core that cannot say leaves reading off.
    public func loadProjectRead() async {
        guard client.supportsProjectRead else { projectRead = nil; return }
        let expectedProject = project
        let saved = try? await client.projectRead(expectedProject)
        guard project == expectedProject else { return }
        projectRead = saved
    }

    /// Whether the person still has to say if the Lead may read this project.
    public func needsReadAnswer() async -> Bool {
        if projectRead == nil { await loadProjectRead() }
        return projectRead?.needsAnswer(for: nextLead.provider) == true
    }

    /// Saves the person's own choice. On a refusal the shown state is Core's, read again.
    @discardableResult
    /// `everywhere` is the answer for every project without its own, and leaves this project's answer alone.
    public func setProjectRead(_ allow: Bool, everywhere: Bool = false) async -> Bool {
        if projectRead == nil { await loadProjectRead() }
        guard let current = projectRead else {
            problem = "Chưa lưu được lựa chọn đọc dự án. Kiểm tra kết nối Core rồi thử lại."
            return false
        }
        let scope: CoreIPC.ReadScope? = client.supportsReadScopes ? (everywhere ? .all : .project) : nil
        if everywhere {
            guard current.all?.allowed != allow else { return true }
        } else if current.allowed == allow, current.isAnswered, !current.needsAnswer(for: nextLead.provider),
                  current.scope != CoreIPC.ReadScope.all.rawValue {
            return true
        }
        let expectedProject = project
        do {
            let saved = try await client.setProjectRead(expectedProject, allow: allow,
                                                        revision: everywhere ? current.all?.revision ?? 0 : current.revision,
                                                        key: Self.newKey(prefix: "read"), scope: scope)
            guard project == expectedProject else { return false }
            projectRead = saved
            return true
        } catch {
            guard project == expectedProject else { return false }
            await loadProjectRead()
            problem = "Chưa lưu được lựa chọn đọc dự án. Kiểm tra kết nối Core rồi thử lại."
            return false
        }
    }

    /// Lists project threads (up to 50 newest). Spends zero CLI calls.
    public func loadThreads(reset: Bool = false, query: String? = nil, archived: Bool? = nil) async {
        guard client.supportsDiscoveryList else { return }
        guard !isLoadingThreads, reset || !threadsComplete else { return }
        let started = generation
        let expectedProject = project
        isLoadingThreads = true
        defer { if started == generation { isLoadingThreads = false } }
        do {
            let before = reset ? nil : threads.last?.thread
            let page = try await client.discoveryList(project: expectedProject, before: before,
                                                      query: query, archived: archived)
            guard started == generation, project == expectedProject else { return }
            let merged = (reset ? [] : threads) + page
            threads = Array(Dictionary(merged.map { ($0.thread, $0) }, uniquingKeysWith: { _, new in new }).values)
                .sorted { $0.thread > $1.thread }
            threadsComplete = page.count < 50
            if reset { problem = nil }
        } catch {
            guard started == generation, project == expectedProject else { return }
            problem = Self.words(for: error)
        }
    }

    /// Opens a new discovery thread for the current project and selected CLI Lead. Spends zero CLI calls.
    @discardableResult
    public func openThread(provider: Runtime? = nil, model: String? = nil, effort: String? = nil,
                           key: String? = nil) async -> CoreIPC.DiscoveryReceipt? {
        guard client.supportsDiscoveryOpen else {
            problem = "Core đang kết nối chưa hỗ trợ trao đổi trước khi tạo run."
            return nil
        }
        let chosenProvider = provider ?? selectedProvider
        let chosenModel = (model ?? selectedModel).trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenEffort = chosenModel.isEmpty ? "" : (effort ?? selectedEffort)
        guard RustCoreClient.validDiscoveryModel(chosenModel) else {
            problem = "Tên model không hợp lệ."
            return nil
        }
        let started = generation
        let expectedProject = project
        isOpening = true
        problem = nil
        defer { if started == generation { isOpening = false } }
        let openKey = key ?? Self.newKey(prefix: "open")
        do {
            let receipt = try await client.discoveryOpen(
                project: expectedProject,
                provider: chosenProvider,
                model: chosenModel.isEmpty ? nil : chosenModel,
                effort: chosenEffort.isEmpty ? nil : chosenEffort,
                key: openKey
            )
            guard started == generation, project == expectedProject else { return nil }
            selectedProvider = chosenProvider
            selectedModel = chosenModel
            selectedEffort = chosenEffort
            await selectThread(receipt.thread)
            await loadThreads(reset: true)
            return receipt
        } catch {
            guard started == generation, project == expectedProject else { return nil }
            problem = Self.words(for: error)
            return nil
        }
    }

    /// The Lead the next conversation opens with.
    public var selectedLead: CoreIPC.LeadRequirement {
        .init(provider: selectedProvider, model: selectedModel, effort: selectedEffort)
    }

    public func use(_ lead: CoreIPC.LeadRequirement) {
        selectedProvider = lead.provider
        selectedModel = lead.model
        selectedEffort = lead.effort
    }

    /// Leaves the open conversation for a new one, which exists only once its first message is sent.
    /// Spends nothing, and every draft stays where it was written.
    public func startNew() {
        guard threadID != nil else { return }
        show(nil)
    }

    /// Sends the draft as the first message of a new conversation named after it. Runs one CLI Lead turn.
    /// When Core cannot open the conversation the draft stays for another try.
    @discardableResult
    public func startConversation() async -> Bool {
        guard canStartConversation else { return false }
        let message = draft
        guard RustCoreClient.fitsDiscoveryText(message) else {
            problem = message.utf8.count > CoreIPC.maxDiscoveryTextBytes
                ? "Tin nhắn vượt giới hạn \(CoreIPC.maxDiscoveryTextBytes) byte UTF-8 (\(message.utf8.count) byte)."
                : "Nhập nội dung tin nhắn."
            return false
        }
        let wanted = destination
        guard let opened = await openThread(), threadID == opened.thread else { return false }
        destination = wanted
        savedDrafts[nil] = nil
        draft = message
        if client.supportsThreadRename, !(await renameThread(title: Self.title(from: message))) {
            // The name is a convenience. It must not hold the message back.
            discardOutstanding()
        }
        guard threadID == opened.thread else { return false }
        return await send()
    }

    /// Sends the draft where the box points: an answer from the CLI, or a hand-over text for the team.
    @discardableResult
    public func send() async -> Bool {
        destination == .team && offersDestination ? await proposeDesign(text: draft) : await sendText()
    }

    /// The first line of a message, at most 60 characters and cut at a word.
    nonisolated static func title(from message: String) -> String {
        let line = message.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) }.map(String.init) ?? message
        let clean = String(String.UnicodeScalarView(line.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : $0 }))
        var title = ""
        for word in clean.split(whereSeparator: \.isWhitespace) {
            let next = title.isEmpty ? String(word) : title + " " + word
            guard next.count <= 60, next.utf8.count <= CoreIPC.maxThreadTitleBytes - 3 else {
                if title.isEmpty {
                    for character in word where title.count < 60 && (title + String(character)).utf8.count <= CoreIPC.maxThreadTitleBytes - 3 {
                        title.append(character)
                    }
                }
                return title + "…"
            }
            title = next
        }
        return title
    }

    /// Selects an existing thread of the current project and loads its latest page.
    public func selectThread(_ id: Int64) async {
        show(id)
        _ = await refresh()
    }

    /// Shows a page already read, without asking Core for it.
    func show(page: CoreIPC.DiscoverySnapshot) {
        show(page.thread)
        applyLatest(page)
    }

    /// Switches to a thread, or to no thread for a new conversation, and restores the draft written there.
    private func show(_ id: Int64?) {
        if threadID != id {
            savedDrafts[threadID] = SavedDraft(text: draft, questionDraft: questionDraft)
        }
        generation += 1
        stopPolling()
        threadID = id
        snapshot = nil
        entries = []
        nextBefore = nil
        lastReadVersion = 0
        live = nil
        thoughts = [:]
        let restoredDraft = savedDrafts[id] ?? SavedDraft()
        draft = restoredDraft.text
        questionDraft = restoredDraft.questionDraft
        activeQuestionsSignature = nil
        destination = .chat
        pickedLead = nil
        if let id, let saved = keys.pending(for: id), saved.project == project {
            var pending = saved
            pending.problem = pending.problem ?? Self.uncertainMessage
            outstanding = pending
        } else {
            outstanding = nil
        }
        problem = nil
        lastStartedRunID = nil
        lastForkedChildID = nil
        timeline = id.map(ThreadTimelineProjection.init(thread:))
        isLoadingTimeline = false
        isSending = false
        isCancelling = false
        isLoadingOlder = false
    }

    // MARK: Reading and paging

    /// Reads the latest snapshot and newest page (limit 1–10). Updates pending entries in place
    /// even when the server version stays unchanged. Ignores late replies for another project/thread.
    @discardableResult
    public func refresh(limit: Int = CoreIPC.discoveryPageLimit) async -> CoreIPC.DiscoverySnapshot? {
        guard client.supportsDiscoveryRead, let id = threadID else { return nil }
        let started = generation
        let expectedProject = project
        do {
            let fresh = try await client.discoveryRead(thread: id, limit: limit)
            guard started == generation, project == expectedProject, threadID == id,
                  fresh.project == expectedProject else { return nil }
            applyLatest(fresh)
            return fresh
        } catch {
            guard started == generation, project == expectedProject, threadID == id else { return nil }
            problem = Self.words(for: error)
            return nil
        }
    }

    /// Reads an earlier page strictly before `nextBefore` with `limit` in 1–10.
    @discardableResult
    public func loadOlder(limit: Int = CoreIPC.discoveryPageLimit) async -> Bool {
        guard client.supportsDiscoveryRead, let id = threadID, let before = nextBefore,
              !isLoadingOlder, (1...CoreIPC.discoveryPageLimit).contains(limit) else { return false }
        let started = generation
        let expectedProject = project
        isLoadingOlder = true
        defer { if started == generation { isLoadingOlder = false } }
        do {
            let page = try await client.discoveryRead(thread: id, before: before, limit: limit)
            guard started == generation, project == expectedProject, threadID == id,
                  page.project == expectedProject else { return false }
            mergeEntries(page.entries)
            nextBefore = page.nextBefore
            return true
        } catch {
            guard started == generation, project == expectedProject, threadID == id else { return false }
            problem = Self.words(for: error)
            return false
        }
    }

    // MARK: Sending text, answering questions, receipt recovery and cancellation

    /// Sends one free-text message using the current server version. Runs one CLI Lead turn.
    @discardableResult
    public func sendText(_ explicitText: String? = nil, key: String? = nil) async -> Bool {
        guard client.supportsDiscoverySend else {
            problem = "Core đang kết nối chưa hỗ trợ gửi tin trao đổi."
            return false
        }
        if outstanding != nil {
            problem = "Đang có một lượt gửi chưa rõ kết quả. Hãy làm mới, gửi lại đúng nội dung cũ hoặc bỏ yêu cầu đó trước."
            return false
        }
        guard let snapshot, let id = threadID, snapshot.thread == id else {
            problem = "Mở một cuộc trò chuyện trước khi gửi tin."
            return false
        }
        guard !snapshot.isReadOnly else {
            problem = "Hội thoại đang ở chế độ chỉ đọc."
            return false
        }
        guard !snapshot.pending else {
            problem = "Lượt trước đang chạy. Chờ xong hoặc hủy lượt đó."
            return false
        }
        guard !snapshot.hasPendingQuestions else {
            problem = "Trả lời nhóm câu hỏi phía trên trước khi gửi tin nhắn thường."
            return false
        }
        let message = explicitText ?? draft
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            problem = "Nhập nội dung tin nhắn."
            return false
        }
        guard !message.contains("\0") else {
            problem = "Nội dung chứa ký tự không hợp lệ."
            return false
        }
        guard message.utf8.count <= CoreIPC.maxDiscoveryTextBytes else {
            problem = "Tin nhắn vượt giới hạn \(CoreIPC.maxDiscoveryTextBytes) byte UTF-8 (\(message.utf8.count) byte)."
            return false
        }
        let request = DiscoveryOutstanding(
            project: project,
            thread: id,
            version: snapshot.version,
            key: key ?? Self.newKey(prefix: "send"),
            payload: .text(message),
            options: messageOptions
        )
        return await execute(request, clearTextDraftOnAccept: explicitText == nil || explicitText == draft)
    }

    /// Sends validated typed answers for the active question group. Runs one CLI Lead turn.
    @discardableResult
    public func sendAnswers(_ explicitAnswers: [CoreIPC.QuestionAnswer]? = nil, key: String? = nil) async -> Bool {
        guard client.supportsDiscoverySend else {
            problem = "Core đang kết nối chưa hỗ trợ gửi câu trả lời."
            return false
        }
        if outstanding != nil {
            problem = "Đang có một lượt gửi chưa rõ kết quả. Hãy làm mới, gửi lại đúng nội dung cũ hoặc bỏ yêu cầu đó trước."
            return false
        }
        guard let snapshot, let id = threadID, snapshot.thread == id else {
            problem = "Mở một cuộc trò chuyện trước khi trả lời."
            return false
        }
        guard !snapshot.isReadOnly else {
            problem = "Hội thoại đang ở chế độ chỉ đọc."
            return false
        }
        guard !snapshot.pending else {
            problem = "Lượt trước đang chạy."
            return false
        }
        guard let questions = snapshot.questions, !questions.isEmpty else {
            problem = "Hiện không có nhóm câu hỏi nào đang chờ trả lời."
            return false
        }
        let rawAnswers: [CoreIPC.QuestionAnswer]
        if let explicitAnswers {
            rawAnswers = CoreIPC.QuestionAnswer.normalized(explicitAnswers, for: questions)
        } else {
            let issues = questionDraft.problems(for: questions)
            if let first = issues.first {
                problem = first
                return false
            }
            rawAnswers = questionDraft.answers(for: questions)
        }
        let request = DiscoveryOutstanding(
            project: project,
            thread: id,
            version: snapshot.version,
            key: key ?? Self.newKey(prefix: "answer"),
            payload: .answers(rawAnswers),
            options: messageOptions
        )
        return await execute(request, clearTextDraftOnAccept: false)
    }

    /// Nil for a Core that knows only one way to talk and one CLI per conversation.
    private var messageOptions: CoreIPC.TurnOptions? {
        CoreIPC.TurnOptions(direct: client.supportsDirectChat ? true : nil, lead: pickedLead).ifAny
    }

    /// Explicit receipt recovery: resends ONLY the exact saved key, version and payload.
    @discardableResult
    public func retryOutstanding() async -> Bool {
        guard let saved = outstanding else { return false }
        guard saved.project == project, saved.thread == threadID else {
            problem = "Yêu cầu chưa rõ không thuộc hội thoại hiện tại."
            return false
        }
        // Both replay entry points must respect the current connection's bounds.
        // A newer assembly cannot stand in for the one identified by the saved digest.
        if case .designStartPlan(let digest) = saved.payload,
           let assembly = snapshot?.assembly, assembly.digest == digest,
           let policy = assembly.executionPolicy {
            let issues = client.workerSupport.issues(policy, team: assembly.team)
            guard issues.isEmpty else {
                problem = issues.joined(separator: " ")
                return false
            }
        }
        var request = saved
        request.problem = nil
        let clearDraft: Bool = if case .text(let text) = request.payload { draft == text } else { request.options?.text == draft }
        return await execute(request, clearTextDraftOnAccept: clearDraft)
    }

    // MARK: Lead P3 · Design review, team assembly and atomic plan start

    /// Requests an asynchronous Lead design draft (consumes 1 CLI Lead turn). With `text` it needs no earlier chat.
    @discardableResult
    public func proposeDesign(text: String? = nil, key: String? = nil) async -> Bool {
        guard client.supportsDesignPropose else {
            problem = "Core đang kết nối chưa hỗ trợ đề xuất thiết kế."
            return false
        }
        if let text, !RustCoreClient.fitsDiscoveryText(text) {
            problem = text.utf8.count > CoreIPC.maxDiscoveryTextBytes
                ? "Tin nhắn vượt giới hạn \(CoreIPC.maxDiscoveryTextBytes) byte UTF-8 (\(text.utf8.count) byte)."
                : "Nhập việc cần giao cho đội."
            return false
        }
        guard checkMutationReady(requireChat: text == nil, allowOpenQuestions: false) else { return false }
        guard let snapshot, let id = threadID else { return false }
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: "design"), payload: .designPropose,
            options: CoreIPC.TurnOptions(lead: pickedLead, text: text).ifAny
        )
        return await execute(request, clearTextDraftOnAccept: text != nil && text == draft)
    }

    /// Saves a local design revision without spending a CLI turn. Produces a new digest.
    @discardableResult
    public func editDesign(_ proposal: CoreIPC.DesignProposal, key: String? = nil) async -> Bool {
        guard client.supportsDesignEdit else {
            problem = "Core đang kết nối chưa hỗ trợ sửa thiết kế cục bộ."
            return false
        }
        guard checkMutationReady(requireChat: true, allowOpenQuestions: false) else { return false }
        guard proposal.isNonBlank else {
            problem = "Điền đủ Mục tiêu, Cách tiếp cận và Tiêu chí nghiệm thu (không chứa ký tự NUL)."
            return false
        }
        guard let snapshot, let id = threadID else { return false }
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: "edit"), payload: .designEdit(proposal)
        )
        return await execute(request, clearTextDraftOnAccept: false)
    }

    /// Explicitly approves or rejects the exact design digest. Approving starts no run.
    @discardableResult
    public func decideDesign(digest: String, decision: CoreIPC.DesignDecision,
                             key: String? = nil) async -> Bool {
        guard client.supportsDesignDecide else {
            problem = "Core đang kết nối chưa hỗ trợ duyệt thiết kế."
            return false
        }
        guard checkMutationReady(requireChat: true, allowOpenQuestions: false) else { return false }
        guard let snapshot, let id = threadID else { return false }
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: decision == .approve ? "approve" : "reject"),
            payload: .designDecide(digest: digest, decision: decision)
        )
        return await execute(request, clearTextDraftOnAccept: false)
    }

    /// Requests either a Lead recommendation (`workers == nil`, 1 CLI turn) or a local explicit
    /// roster preview (`workers` nonempty, 0 CLI turns). Never called automatically on approval.
    @discardableResult
    public func proposeTeam(preset: String, test: String, workers: [String]? = nil,
                            workerQuestions: Bool = false,
                            executionPolicy: CoreIPC.ExecutionPolicy? = nil,
                            lead: CoreIPC.TeamLead? = nil,
                            key: String? = nil) async -> Bool {
        guard client.supportsTeamPropose else {
            problem = "Core đang kết nối chưa hỗ trợ xem trước đội."
            return false
        }
        guard checkMutationReady(requireChat: true, allowOpenQuestions: false) else { return false }
        guard let snapshot, let id = threadID else { return false }
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: workers == nil ? "recommend" : "select"),
            payload: .teamPropose(preset: preset, test: test, workers: workers,
                                  workerQuestions: workerQuestions, executionPolicy: executionPolicy),
            options: CoreIPC.TurnOptions(teamLead: lead).ifAny
        )
        return await execute(request, clearTextDraftOnAccept: false)
    }

    /// Starts one linked interactive coordinate run for the exact reviewed assembly digest.
    /// Never calls `v1.start`. Returns the run ID on success, or nil on refusal/uncertain reply.
    @discardableResult
    public func startPlan(assemblyDigest: String, key: String? = nil) async -> Int64? {
        guard client.supportsDesignStartPlan else {
            problem = "Core đang kết nối chưa hỗ trợ tạo kế hoạch từ thiết kế."
            return nil
        }
        guard checkMutationReady(requireChat: true, allowOpenQuestions: false) else { return nil }
        guard let snapshot, let id = threadID else { return nil }
        if let assembly = snapshot.assembly, assembly.digest == assemblyDigest, let policy = assembly.executionPolicy {
            let issues = client.workerSupport.issues(policy, team: assembly.team)
            guard issues.isEmpty else {
                problem = issues.joined(separator: " ")
                return nil
            }
        }
        lastStartedRunID = nil
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: "plan"),
            payload: .designStartPlan(digest: assemblyDigest)
        )
        guard await execute(request, clearTextDraftOnAccept: false) else { return nil }
        return lastStartedRunID ?? self.snapshot?.runId
    }

    /// Explicit receipt recovery for an uncertain `v1.design_start_plan`. Returns the linked run ID.
    @discardableResult
    public func retryStartPlan() async -> Int64? {
        guard case .designStartPlan = outstanding?.payload else { return nil }
        lastStartedRunID = nil
        guard await retryOutstanding() else { return nil }
        return lastStartedRunID ?? snapshot?.runId
    }

    /// One press of "Giao cho đội": saves an edited text, approves that exact text, lets Core review the team
    /// and starts the plan. Each step is an ordinary request with its own key. The first refusal or uncertain
    /// reply stops the chain with `problem` or `outstanding` set, and the next press goes on from what Core
    /// saved. The team is always reviewed again: that is local, and an old review can name an old preset.
    /// `again` hands over work that already has a run: the text is saved anew, which starts a new review.
    @discardableResult
    public func handOver(_ order: CoreIPC.HandoverOrder, again: Bool = false) async -> Int64? {
        guard !isHandingOver, let thread = threadID else { return nil }
        let isLinked = snapshot?.runId != nil
        if !again, let run = snapshot?.runId {
            problem = "Bản giao việc này đã được giao ở Run #\(run)."
            return nil
        }
        isHandingOver = true
        defer { isHandingOver = false }
        let expectedProject = project
        // Opening another conversation between two steps ends the hand-over instead of moving it there.
        func isHere() -> Bool { threadID == thread && project == expectedProject }

        if isLinked || !order.design.matches(snapshot?.design) {
            guard await editDesign(order.design), isHere() else { return nil }
        }
        guard let design = snapshot?.design, order.design.matches(design) else {
            problem = "Bản giao việc vừa đổi ở nơi khác. Xem lại rồi bấm Giao cho đội lần nữa."
            return nil
        }
        if snapshot?.approved != true {
            guard await decideDesign(digest: design.digest, decision: .approve), isHere() else { return nil }
        }
        guard await proposeTeam(preset: order.preset, test: order.test, workers: order.workers,
                                workerQuestions: order.workerQuestions, executionPolicy: order.executionPolicy, lead: order.teamLead),
              isHere() else { return nil }
        guard let assembly = snapshot?.assembly else {
            problem = "Chưa đọc được đội Core vừa kiểm tra. Bấm Giao cho đội lần nữa."
            return nil
        }
        if let difference = order.difference(from: assembly) {
            problem = "Chưa giao việc: \(difference) trên Core đã khác thẻ này. Xem lại thẻ rồi bấm Giao cho đội lần nữa."
            return nil
        }
        let run = await startPlan(assemblyDigest: assembly.digest)
        if run != nil { destination = .chat }
        return run
    }

    // MARK: Lead P4 · Thread continuity, passive registry & preference routing

    /// Local mutation: renames the active thread (1–200 UTF-8 bytes, no control characters).
    @discardableResult
    public func renameThread(title: String, key: String? = nil) async -> Bool {
        guard client.supportsThreadRename else {
            problem = "Core đang kết nối chưa hỗ trợ đổi tên hội thoại."
            return false
        }
        guard RustCoreClient.validThreadTitle(title) else {
            problem = "Tên hội thoại không hợp lệ (1–200 byte UTF-8, không chứa ký tự điều khiển)."
            return false
        }
        guard checkMutationReady(requireChat: false, allowOpenQuestions: true) else { return false }
        guard let snapshot, let id = threadID else { return false }
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: "rename"),
            payload: .threadRename(title: title)
        )
        let ok = await execute(request, clearTextDraftOnAccept: false)
        if ok { await loadThreads(reset: true, query: activeSearchQuery, archived: showArchivedThreads ? true : nil) }
        return ok
    }

    /// Saves the person's own note for the CLI. Empty text removes it. Local only, and no approval changes.
    @discardableResult
    public func saveNote(_ text: String, key: String? = nil) async -> Bool {
        guard client.supportsThreadNote else {
            problem = "Core đang kết nối chưa hỗ trợ ghi nhớ."
            return false
        }
        guard text.utf8.count <= CoreIPC.ThreadNote.maxBytes, !text.contains("\0") else {
            problem = "Ghi nhớ dài tối đa \(CoreIPC.ThreadNote.maxBytes) byte UTF-8 (hiện \(text.utf8.count))."
            return false
        }
        guard checkMutationReady(requireChat: false, allowOpenQuestions: true), let snapshot, let id = threadID else { return false }
        let request = DiscoveryOutstanding(project: project, thread: id, version: snapshot.version,
                                           key: key ?? Self.newKey(prefix: "note"), payload: .threadNote(text: text))
        return await execute(request, clearTextDraftOnAccept: false)
    }

    /// Local mutation: archives or restores the active thread. Blocks archiving active linked work.
    @discardableResult
    public func archiveThread(_ archived: Bool, key: String? = nil) async -> Bool {
        guard client.supportsThreadArchive else {
            problem = "Core đang kết nối chưa hỗ trợ lưu trữ hội thoại."
            return false
        }
        if outstanding != nil {
            problem = "Đang có một yêu cầu chưa rõ kết quả. Hãy làm mới, gửi lại đúng nội dung cũ hoặc bỏ yêu cầu đó trước."
            return false
        }
        guard let snapshot, let id = threadID, snapshot.thread == id else {
            problem = "Mở một hội thoại trước."
            return false
        }
        if archived && snapshot.hasActiveLinkedRun {
            problem = "Không thể lưu trữ khi hội thoại còn run đang hoạt động."
            return false
        }
        if snapshot.pending {
            problem = "Đang có lượt chạy. Chờ xong hoặc hủy trước."
            return false
        }
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: archived ? "archive" : "restore"),
            payload: .threadArchive(archived: archived)
        )
        let ok = await execute(request, clearTextDraftOnAccept: false)
        if ok { await loadThreads(reset: true, query: activeSearchQuery, archived: showArchivedThreads ? true : nil) }
        return ok
    }

    /// Forks the active thread at `atVersion` and optionally selects the returned child thread.
    @discardableResult
    public func forkThread(atVersion: Int64? = nil, title: String, switchToChild: Bool = true,
                           key: String? = nil) async -> Int64? {
        guard client.supportsThreadFork else {
            problem = "Core đang kết nối chưa hỗ trợ tách nhánh hội thoại."
            return nil
        }
        guard RustCoreClient.validThreadTitle(title) else {
            problem = "Tên nhánh hội thoại không hợp lệ (1–200 byte UTF-8, không chứa ký tự điều khiển)."
            return nil
        }
        guard checkMutationReady(requireChat: false, allowOpenQuestions: true) else { return nil }
        guard let snapshot, let id = threadID else { return nil }
        let forkAt = atVersion ?? snapshot.version
        lastForkedChildID = nil
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: "fork"),
            payload: .threadFork(atVersion: forkAt, title: title)
        )
        guard await execute(request, clearTextDraftOnAccept: false), let child = lastForkedChildID else {
            return nil
        }
        await loadThreads(reset: true, query: activeSearchQuery, archived: showArchivedThreads ? true : nil)
        if switchToChild {
            await selectThread(child)
        }
        return child
    }

    /// Passive local provider inventory for a saved preset. Spends zero CLI calls.
    public func loadProviderRegistry(preset: String) async throws -> CoreIPC.ProviderRegistry {
        guard client.supportsProviderRegistry else { throw IPCError.unsupported("v1.provider_registry") }
        guard let id = threadID else { throw IPCError.invalidRequest }
        return try await client.providerRegistry(thread: id, preset: preset)
    }

    /// Deterministic local preference routing over a saved preset (`v1.team_route`).
    @discardableResult
    public func routeTeam(preset: String, test: String, routing: [CoreIPC.TeamRouteRule],
                          workerQuestions: Bool = false,
                          executionPolicy: CoreIPC.ExecutionPolicy? = nil,
                          lead: CoreIPC.TeamLead? = nil,
                          key: String? = nil) async -> Bool {
        guard client.supportsTeamRoute else {
            problem = "Core đang kết nối chưa hỗ trợ định tuyến đội theo ưu tiên."
            return false
        }
        guard checkMutationReady(requireChat: true, allowOpenQuestions: false) else { return false }
        guard let snapshot, let id = threadID else { return false }
        let request = DiscoveryOutstanding(
            project: project, thread: id, version: snapshot.version,
            key: key ?? Self.newKey(prefix: "route"),
            payload: .teamRoute(preset: preset, test: test, routing: routing,
                                workerQuestions: workerQuestions, executionPolicy: executionPolicy),
            options: CoreIPC.TurnOptions(teamLead: lead).ifAny
        )
        return await execute(request, clearTextDraftOnAccept: false)
    }

    /// Fetches the next pinned page (if `hasMore == true`) or polls the live tail without `through`.
    @discardableResult
    public func loadTimelinePage(limit: Int = CoreIPC.defaultThreadTimelineLimit) async -> CoreIPC.ThreadTimelinePage? {
        guard client.supportsThreadTimeline, let id = threadID, !isLoadingTimeline else { return nil }
        let started = generation
        let expectedProject = project
        isLoadingTimeline = true
        defer { if started == generation { isLoadingTimeline = false } }
        var projection = timeline ?? ThreadTimelineProjection(thread: id)
        if projection.thread != id { projection = ThreadTimelineProjection(thread: id) }
        let query = projection.nextQuery
        do {
            let page = try await client.threadTimeline(
                thread: id, after: query.after, through: query.through, limit: limit
            )
            guard started == generation, project == expectedProject, threadID == id else { return nil }
            _ = try projection.apply(page)
            timeline = projection
            return page
        } catch {
            guard started == generation, project == expectedProject, threadID == id else { return nil }
            problem = Self.words(for: error)
            return nil
        }
    }

    private var activeSearchQuery: String? {
        let trimmed = threadSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The next page of the list as it is filtered now.
    public func loadMoreThreads() async {
        await loadThreads(query: activeSearchQuery, archived: showArchivedThreads ? true : nil)
    }

    public func searchThreads() async {
        await loadThreads(reset: true, query: activeSearchQuery, archived: showArchivedThreads ? true : nil)
    }

    private func checkMutationReady(requireChat: Bool, allowOpenQuestions: Bool) -> Bool {
        if outstanding != nil {
            problem = "Đang có một yêu cầu chưa rõ kết quả. Hãy làm mới, gửi lại đúng nội dung cũ hoặc bỏ yêu cầu đó trước."
            return false
        }
        guard let snapshot, let id = threadID, snapshot.thread == id else {
            problem = "Mở một cuộc trò chuyện trước."
            return false
        }
        guard !isReadOnly else {
            problem = "Hội thoại đang ở chế độ chỉ đọc."
            return false
        }
        guard !snapshot.pending else {
            problem = "Lượt trước đang chạy. Chờ xong hoặc hủy lượt đó."
            return false
        }
        // A text written straight to the team needs no earlier chat.
        if requireChat && !snapshot.hasChat && snapshot.design == nil {
            problem = "Cần ít nhất một lượt trò chuyện hoàn tất trước."
            return false
        }
        if !allowOpenQuestions && snapshot.hasPendingQuestions {
            problem = "Trả lời hết câu hỏi hiện tại trước khi tiếp tục."
            return false
        }
        return true
    }

    /// Discards the uncertain send state without sending anything to Core.
    public func discardOutstanding() {
        if let id = outstanding?.thread ?? threadID {
            keys.forget(thread: id)
        }
        outstanding = nil
        problem = nil
        focusRecoveryToken += 1
    }

    /// Cooperatively cancels the pending Lead turn at the current server version, then re-reads.
    @discardableResult
    public func cancelPending() async -> Bool {
        guard client.supportsDiscoveryCancel else {
            problem = "Core đang kết nối chưa hỗ trợ hủy lượt."
            return false
        }
        guard let snapshot, let id = threadID, snapshot.thread == id, snapshot.pending, !isCancelling else {
            return false
        }
        let started = generation
        let expectedProject = project
        isCancelling = true
        live = nil
        defer { if started == generation { isCancelling = false } }
        do {
            _ = try await client.discoveryCancel(thread: id, version: snapshot.version)
            guard started == generation, project == expectedProject, threadID == id else { return false }
            problem = nil
            _ = await refresh()
            focusRecoveryToken += 1
            return true
        } catch IPCError.remote(_, let message) {
            guard started == generation, project == expectedProject, threadID == id else { return false }
            // Re-read after refusal (for example if the turn already settled) without retrying.
            _ = await refresh()
            problem = Self.remoteMessage(message)
            focusRecoveryToken += 1
            return false
        } catch {
            guard started == generation, project == expectedProject, threadID == id else { return false }
            problem = Self.words(for: error)
            return false
        }
    }

    // MARK: Polling and settlement

    public func startPolling() {
        guard pollTask == nil, snapshot?.pending == true, threadID != nil else { return }
        let started = generation
        let expectedProject = project
        let expectedThread = threadID
        let interval = client.supportsDiscoveryPreview ? previewInterval : pollInterval
        pollTask = Task { [weak self] in
            var lastSaved = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                let isCurrent = { self.generation == started && self.project == expectedProject && self.threadID == expectedThread }
                guard isCurrent() else { return }
                if await self.followLive(while: isCurrent), ContinuousClock.now - lastSaved < self.savedReadInterval { continue }
                guard !Task.isCancelled, isCurrent() else { return }
                lastSaved = ContinuousClock.now
                // Only the running turn changes here, and earlier replies may be long.
                let latest = await self.refresh(limit: self.entries.isEmpty ? CoreIPC.discoveryPageLimit : 1)
                if latest?.pending == false { return }
            }
        }
    }

    /// Reads the pending turn's preview. False when there is nothing to follow, so the saved turn is read instead.
    private func followLive(while isCurrent: () -> Bool) async -> Bool {
        guard client.supportsDiscoveryPreview, !isCancelling, let snapshot, snapshot.pending else { return false }
        var turn = live.flatMap { $0.version == snapshot.version ? $0 : nil } ?? LiveTurn(thread: snapshot.thread, version: snapshot.version)
        let shown = turn
        // A long reply that is behind catches up in one go, at 16 KiB a read.
        for _ in 0..<Self.maxPreviewReads {
            guard let read = try? await client.discoveryPreview(thread: snapshot.thread, version: snapshot.version, after: turn.point),
                  isCurrent(), !isCancelling, self.snapshot?.pending == true, self.snapshot?.version == snapshot.version else { return false }
            guard turn.apply(read), turn.hasMore else { break }
        }
        // Unchanged reads redraw nothing.
        if turn != shown { live = turn }
        return true
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Refreshes until the active thread is no longer pending, even when version stays the same.
    public func waitUntilSettled(timeout: Duration = .seconds(20)) async throws -> CoreIPC.DiscoverySnapshot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let fresh = await refresh(), !fresh.pending {
                return fresh
            }
            try await Task.sleep(for: pollInterval)
        }
        if let latest = await refresh(), !latest.pending {
            return latest
        }
        throw IPCError.invalidResponse
    }

    // MARK: Internals

    private func execute(_ request: DiscoveryOutstanding, clearTextDraftOnAccept: Bool) async -> Bool {
        guard !isSending else { return false }
        let started = generation
        let expectedProject = project
        let expectedThread = request.thread
        keys.save(request)
        outstanding = request
        isSending = true
        problem = nil

        do {
            var startedRun: Int64?
            var forkedChild: Int64?
            switch request.payload {
            case .text(let text):
                _ = try await client.discoverySend(
                    thread: request.thread, version: request.version, key: request.key, text: text, options: request.options
                )
            case .answers(let answers):
                _ = try await client.discoveryAnswer(
                    thread: request.thread, version: request.version, key: request.key, answers: answers, options: request.options
                )
            case .designPropose:
                _ = try await client.designPropose(
                    thread: request.thread, version: request.version, key: request.key, options: request.options
                )
            case .designEdit(let proposal):
                _ = try await client.designEdit(
                    thread: request.thread, version: request.version, key: request.key, design: proposal
                )
            case .designDecide(let digest, let decision):
                _ = try await client.designDecide(
                    thread: request.thread, version: request.version, key: request.key,
                    digest: digest, decision: decision
                )
            case .teamPropose(let preset, let test, let workers, let workerQuestions, let policy):
                _ = try await client.teamPropose(
                    thread: request.thread, version: request.version, key: request.key,
                    preset: preset, test: test, workers: workers,
                    workerQuestions: workerQuestions, executionPolicy: policy, lead: request.options?.teamLead
                )
            case .teamRoute(let preset, let test, let routing, let workerQuestions, let policy):
                _ = try await client.teamRoute(
                    thread: request.thread, version: request.version, key: request.key,
                    preset: preset, test: test, routing: routing,
                    workerQuestions: workerQuestions, executionPolicy: policy, lead: request.options?.teamLead
                )
            case .designStartPlan(let digest):
                let started = try await client.designStartPlan(
                    thread: request.thread, version: request.version, key: request.key, digest: digest
                )
                startedRun = started.id
            case .threadRename(let title):
                _ = try await client.threadRename(
                    thread: request.thread, version: request.version, key: request.key, title: title
                )
            case .threadArchive(let archived):
                _ = try await client.threadArchive(
                    thread: request.thread, version: request.version, key: request.key, archived: archived
                )
            case .threadFork(let atVersion, let title):
                let forked = try await client.threadFork(
                    thread: request.thread, version: request.version, key: request.key,
                    atVersion: atVersion, title: title
                )
                forkedChild = forked.child
            case .threadNote(let text):
                _ = try await client.saveThreadNote(
                    thread: request.thread, version: request.version, key: request.key, text: text
                )
            }
            keys.forget(thread: expectedThread)
            guard started == generation, project == expectedProject, threadID == expectedThread else {
                return false
            }
            outstanding = nil
            isSending = false
            problem = nil
            if let startedRun { lastStartedRunID = startedRun }
            if let forkedChild { lastForkedChildID = forkedChild }
            if clearTextDraftOnAccept { draft = "" }
            _ = await refresh()
            return true
        } catch IPCError.remote(_, let message) {
            // Core explicitly rejected the request: clear outstanding, refresh without resubmitting,
            // and keep the user's draft / question answers intact.
            keys.forget(thread: expectedThread)
            guard started == generation, project == expectedProject, threadID == expectedThread else {
                return false
            }
            outstanding = nil
            isSending = false
            _ = await refresh()
            problem = Self.remoteMessage(message)
            focusRecoveryToken += 1
            return false
        } catch IPCError.unsupported(let method) {
            keys.forget(thread: expectedThread)
            guard started == generation, project == expectedProject, threadID == expectedThread else {
                return false
            }
            outstanding = nil
            isSending = false
            problem = "Core không hỗ trợ \(method)."
            return false
        } catch IPCError.invalidRequest {
            keys.forget(thread: expectedThread)
            guard started == generation, project == expectedProject, threadID == expectedThread else {
                return false
            }
            outstanding = nil
            isSending = false
            problem = "Yêu cầu không hợp lệ. Kiểm tra độ dài (tối đa 8.192 byte UTF-8) hoặc lựa chọn câu trả lời."
            return false
        } catch {
            // Transport or response framing error: Core may have accepted the send. Keep the exact
            // key, version and payload, block conflicting sends, and perform a read-only refresh.
            var uncertain = request
            uncertain.problem = Self.uncertainMessage
            keys.save(uncertain)
            guard started == generation, project == expectedProject, threadID == expectedThread else {
                return false
            }
            outstanding = uncertain
            isSending = false
            _ = await refresh()
            focusRecoveryToken += 1
            return false
        }
    }

    private func applyLatest(_ fresh: CoreIPC.DiscoverySnapshot) {
        let wasPending = snapshot?.pending == true
        let hadEntries = !entries.isEmpty
        mergeEntries(fresh.entries)

        // Maintain `nextBefore` without discarding earlier pages that were already loaded.
        if !hadEntries {
            nextBefore = fresh.nextBefore
        } else if fresh.nextBefore == nil {
            nextBefore = nil
        } else if !hasContiguousPrefixFromVersionOne() {
            let lowest = entries.first?.version ?? fresh.nextBefore ?? 1
            if let pageFirst = fresh.entries.first?.version, hasGapBelow(pageFirst) {
                nextBefore = pageFirst
            } else {
                nextBefore = lowest > 1 ? lowest : nil
            }
        } else {
            nextBefore = nil
        }

        // Preserve typed answers across reconnects and failed answer turns; clear only when
        // the active question group resolves or changes to a new group.
        let newQuestions = fresh.questions?.isEmpty == true ? nil : fresh.questions
        if newQuestions == nil {
            questionDraft = QuestionDraft()
            activeQuestionsSignature = nil
        } else if activeQuestionsSignature != nil, activeQuestionsSignature != newQuestions {
            questionDraft = QuestionDraft()
            activeQuestionsSignature = newQuestions
        } else {
            activeQuestionsSignature = newQuestions
        }

        snapshot = fresh
        if pickedLead == fresh.leadRequirement { pickedLead = nil }
        lastReadVersion = fresh.version
        if let idx = threads.firstIndex(where: { $0.thread == fresh.thread }) {
            let existing = threads[idx]
            threads[idx] = CoreIPC.DiscoveryThreadSummary(
                thread: fresh.thread, version: fresh.version, provider: fresh.provider,
                model: fresh.model, title: fresh.title ?? existing.title, archived: fresh.archived
            )
        }

        if fresh.pending {
            startPolling()
        } else {
            stopPolling()
            // Only a saved reply keeps its reasoning. A failed or cancelled turn leaves nothing partial behind.
            if let live, let thought = live.thought, entries.contains(where: { $0.version == live.version && $0.state == "done" }) {
                thoughts[live.version] = thought
            }
            live = nil
            if wasPending {
                focusRecoveryToken += 1
            }
        }
    }

    private func mergeEntries(_ fresh: [CoreIPC.DiscoveryEntry]) {
        var byVersion = Dictionary(uniqueKeysWithValues: entries.map { ($0.version, $0) })
        for entry in fresh {
            byVersion[entry.version] = entry
        }
        entries = byVersion.values.sorted { $0.version < $1.version }
    }

    private func hasContiguousPrefixFromVersionOne() -> Bool {
        guard entries.first?.version == 1 else { return false }
        return zip(entries, entries.dropFirst()).allSatisfy { $1.version == $0.version + 1 }
    }

    private func hasGapBelow(_ version: Int64) -> Bool {
        let lower = entries.filter { $0.version < version }
        guard let lastLower = lower.last else { return false }
        return lastLower.version + 1 < version
    }

    public static func newKey(prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.lowercased())"
    }

    static let uncertainMessage = "Chưa rõ Core đã nhận yêu cầu này chưa. Làm mới để kiểm tra hoặc gửi lại đúng nội dung cũ."

    static func remoteMessage(_ message: String) -> String {
        if let issue = DiscoveryText.catalogIssue(message) { return issue }
        let lower = message.lowercased()
        if lower.contains("preset must retain the discovery lead") {
            return "Lead của preset phải giữ đúng CLI, model và effort của hội thoại."
        }
        if lower.contains("stale design") {
            return "Thiết kế đã thay đổi. Đã làm mới bản mới nhất; hãy rà soát và quyết định lại."
        }
        if lower.contains("preview or preset changed") {
            return "Đội vừa thay đổi. Xem lại bản giao việc rồi bấm Giao cho đội lần nữa."
        }
        if lower.contains("stale") || lower.contains("pending") {
            return "Hội thoại đã thay đổi ở nơi khác hoặc có lượt đang chạy. Đã làm mới mà chưa gửi lại yêu cầu của bạn."
        }
        if lower.contains("while one is active") {
            return "Dự án còn một run chưa xong. Hoàn tất hoặc hủy run đó rồi giao việc tiếp."
        }
        if lower.contains("8192") {
            return "Nội dung vượt giới hạn 8.192 byte UTF-8."
        }
        if lower.contains("limit reached") {
            return "Hội thoại đã đạt giới hạn 256 phiên bản nên chỉ còn ở chế độ đọc."
        }
        if lower.contains("archived") {
            return "Hội thoại đã lưu trữ nên không nhận tin mới."
        }
        if lower.contains("project directory changed") {
            return "Thư mục dự án đã đổi vị trí hoặc bị thay thế. Core từ chối gắn lại hội thoại cũ."
        }
        return "Core từ chối: \(message)"
    }

    static func words(for error: Error) -> String {
        switch error {
        case IPCError.remote(_, let message): remoteMessage(message)
        case IPCError.unsupported(let method): "Core đang kết nối chưa hỗ trợ \(method)."
        case IPCError.invalidRequest: "Yêu cầu không hợp lệ."
        case IPCError.invalidResponse: "Dữ liệu trả về từ Core không hợp lệ."
        default: "Không kết nối được Core. Kiểm tra dịch vụ rồi làm mới."
        }
    }
}
