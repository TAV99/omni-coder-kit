extension CoreIPC {
    /// Freeze the exact status on display. No consent field exists on the wire.
    public struct LocalDelivery: Encodable, Hashable, Sendable {
        public let id: Int64
        public let project, head, branch, digest, testedDigest: String

        public init?(_ status: GitStatus) {
            guard status.canCommit, status.state == "ready", let path = status.project, path.hasPrefix("/"),
                  let base = status.head, let target = status.branch, let reviewed = status.digest,
                  let tested = status.testedDigest, ![base, target, reviewed, tested].contains("") else { return nil }
            id = status.id
            project = path
            head = base
            branch = target
            digest = reviewed
            testedDigest = tested
        }
    }
}

extension RustCoreClient {
    public func requestDelivery(_ plan: CoreIPC.LocalDelivery) async throws -> Bool {
        struct Receipt: Decodable, Sendable {
            let id: Int64
            let created: Bool
            let branch, commit: String?
        }
        let receipt: Receipt = try await call("v1.git_delivery", plan)
        guard receipt.id == plan.id,
              !receipt.created || (receipt.branch == plan.branch && receipt.commit?.isEmpty == false)
        else { throw IPCError.invalidResponse }
        return receipt.created
    }
}
