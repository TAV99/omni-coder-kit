import Foundation

// K3a: a conversation's reply and reasoning summary while the CLI is still writing.
// Wire contract: native/IPC.md, "Live replies in discovery". Untrusted, transient and never history.

extension CoreIPC {
    /// `v1.health.discovery_preview_capabilities`. Its version is independent of the protocol.
    public struct DiscoveryPreviewCapabilities: Decodable, Sendable, Equatable {
        public static let supportedVersion = 1
        public let version: Int
    }

    /// One `v1.discovery_preview` read. Core answers it from memory.
    public struct DiscoveryPreview: Decodable, Sendable, Equatable {
        public let thread, version: Int64
        public let generation, revision: Int
        public let state: String
        public let text, thinking: String
        /// Where `text` starts in the whole reply, and how long that is. Nil from a Core that always sends it from 0.
        public let from, total, epoch: Int?
    }

    /// Where the next read of a running reply goes on. `epoch` grows when Core changed text it had already shown.
    public struct PreviewPoint: Sendable, Equatable {
        public var from = 0, generation = 0, epoch = 0

        public init(from: Int = 0, generation: Int = 0, epoch: Int = 0) {
            self.from = from
            self.generation = generation
            self.epoch = epoch
        }
    }
}

/// What a running turn has shown so far. It lives in memory only.
public struct LiveTurn: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case waiting, thinking, reading, answering, complete }

    /// Reasoning kept for the open app after its turn ended. Core never saves it.
    public struct Thought: Sendable, Equatable {
        public let text: String
        public let seconds: Int
    }

    public let thread, version: Int64
    public private(set) var phase = Phase.waiting
    public private(set) var text = ""
    /// Reasoning of every call in the turn: Core clears it for each new call.
    public var thinking: String { earlier.isEmpty || current.isEmpty ? earlier + current : earlier + "\n\n" + current }

    private var earlier = "", current = ""
    private var generation = 0, revision = -1, epoch = 0, total = 0
    private var thinkingFrom: Date?, thinkingTo: Date?

    public var point: CoreIPC.PreviewPoint { .init(from: text.utf8.count, generation: generation, epoch: epoch) }
    /// Core holds more of the reply than the last read brought.
    public var hasMore: Bool { total > text.utf8.count }

    public init(thread: Int64, version: Int64) {
        self.thread = thread
        self.version = version
    }

    public var thought: Thought? {
        guard !thinking.isEmpty, let thinkingFrom else { return nil }
        return .init(text: thinking, seconds: max(1, Int((thinkingTo ?? thinkingFrom).timeIntervalSince(thinkingFrom).rounded())))
    }

    /// Applies one read. An older or foreign read changes nothing and returns false.
    @discardableResult
    public mutating func apply(_ read: CoreIPC.DiscoveryPreview, at now: Date = .now) -> Bool {
        guard read.thread == thread, read.version == version else { return false }
        // One revision of a long reply takes several reads.
        let continues = read.generation == generation && read.revision == revision && read.epoch == epoch
            && read.from == text.utf8.count && !read.text.isEmpty
        guard continues || read.generation > generation || (read.generation == generation && read.revision > revision) else { return false }
        if read.generation > generation {
            earlier = thinking
            current = ""
        }
        let follows = read.generation == generation && (read.epoch ?? 0) == epoch && read.from == text.utf8.count
        generation = read.generation
        revision = read.revision
        epoch = read.epoch ?? 0
        if let from = read.from, from > 0 {
            // A piece that does not follow the shown text: read it again from the start.
            text = follows ? text + read.text : ""
        } else {
            text = read.text
        }
        total = read.total ?? text.utf8.count
        // Turning a preview off hides the call's text, and its reasoning with it.
        current = read.thinking
        phase = switch read.state {
        case "thinking": .thinking
        case "reading": .reading
        case "answering": .answering
        case "complete": .complete
        default: .waiting
        }
        if !current.isEmpty, thinkingFrom == nil { thinkingFrom = now }
        if phase == .thinking { thinkingTo = nil } else if thinkingFrom != nil, thinkingTo == nil { thinkingTo = now }
        return true
    }
}

extension RustCoreClient {
    private struct PreviewQuery: Encodable { let thread, version: Int64; let from, generation, epoch: Int? }
    private static let previewBytes = 16_384

    public static func supportsDiscoveryPreview(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.discovery_preview")
            && health.discoveryPreviewCapabilities?.version == CoreIPC.DiscoveryPreviewCapabilities.supportedVersion
    }

    public var supportsDiscoveryPreview: Bool { Self.supportsDiscoveryPreview(health) }

    /// Nil when Core holds nothing for this turn: it settled, was cancelled, or Core restarted.
    /// `point` brings only the text after it, when Core can do that.
    public func discoveryPreview(thread: Int64, version: Int64,
                                 after point: CoreIPC.PreviewPoint = .init()) async throws -> CoreIPC.DiscoveryPreview? {
        guard supportsDiscoveryPreview else { throw IPCError.unsupported("v1.discovery_preview") }
        guard thread > 0, version > 0 else { throw IPCError.invalidRequest }
        let read: CoreIPC.DiscoveryPreview = try await call("v1.discovery_preview", PreviewQuery(
            thread: thread, version: version, from: supportsPreviewFrom ? point.from : nil,
            generation: supportsPreviewFrom ? point.generation : nil, epoch: supportsPreviewFrom ? point.epoch : nil))
        guard read.thread == thread, read.version == version, read.generation >= 0, read.revision >= 0,
              read.from ?? 0 >= 0, (read.total ?? Int.max) >= (read.from ?? 0),
              read.text.utf8.count <= Self.previewBytes, read.thinking.utf8.count <= Self.previewBytes else {
            throw IPCError.invalidResponse
        }
        return read.state == "none" ? nil : read
    }
}
