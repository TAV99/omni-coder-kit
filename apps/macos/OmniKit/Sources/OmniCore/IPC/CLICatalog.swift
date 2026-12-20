import Foundation

/// `v1.cli_status` and `v1.models`: each CLI's install and sign-in state and
/// its model catalog. Core runs the CLIs in its sandbox with fixed arguments
/// and no model turn; the app only shows what Core returns.
extension CoreIPC {
    public enum CLIState: String, Codable, Sendable {
        case notInstalled = "not_installed", signedOut = "signed_out", ready, unknown

        /// A state a newer Core adds reads as unknown, never as ready.
        public init(from decoder: Decoder) throws {
            self = CLIState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public struct CLIStatus: Codable, Sendable, Equatable {
        public let provider: Runtime
        public let state: CLIState
        public let version: String
        public let executable, editorIssue: String?
        public let workerPinEligible: Bool
        /// A fixed code from Core: timeout, keyring_locked, unrecognized_output, start_failed or interrupted.
        public let reason: String
        /// The CLI's own sign-in command, from Core's fixed list.
        public let signInCommand: [String]
    }

    public struct CLIStatusReport: Codable, Sendable, Equatable {
        public let hasChecked: Bool
        public let checkedAt: Int64?
        public let rows: [CLIStatus]

        public func row(_ runtime: Runtime) -> CLIStatus? { rows.first { $0.provider == runtime } }
    }

    public struct ModelOption: Codable, Sendable, Equatable, Identifiable {
        /// The value passed as `--model`.
        public let id: String
        public let label: String
        public let isDefault: Bool
        /// What a Claude alias runs, such as `claude-sonnet-5-5` for `sonnet`; empty otherwise.
        public let resolvedModel: String
        public let efforts: [String]
        public let defaultEffort: String

        public init(id: String, label: String, isDefault: Bool = false, resolvedModel: String = "",
                    efforts: [String] = [], defaultEffort: String = "") {
            self.id = id
            self.label = label
            self.isDefault = isDefault
            self.resolvedModel = resolvedModel
            self.efforts = efforts
            self.defaultEffort = defaultEffort
        }

        /// No effort (the default) is always allowed; otherwise one of this model's levels.
        public func allows(effort: String?) -> Bool {
            guard let effort, !effort.isEmpty else { return true }
            return efforts.contains(effort)
        }

        /// The level an agy id fixes with its suffix, such as `-high`.
        public var fixedEffort: String? {
            efforts.count == 1 && defaultEffort == efforts[0] ? efforts[0] : nil
        }

        /// The effort to keep after switching to `newModel`; nil means the default.
        /// The CLI default model (nil) takes no effort because its levels are unknown.
        public static func keptEffort(_ effort: String?, newModel: ModelOption?) -> String? {
            guard let effort, !effort.isEmpty, let newModel, newModel.efforts.contains(effort) else { return nil }
            return effort
        }
    }
}

extension CoreIPC.ModelOption {
    /// Why a saved choice no longer fits its CLI's catalog, mirroring Core's save check.
    /// A catalog that is not loaded yet is left to Core, which checks again on save.
    public static func problem(_ agent: CoreIPC.Agent, catalogs: [Runtime: CoreIPC.ModelCatalog]) -> String? {
        guard agent.connection == "cli" else { return nil }
        if let issue = problem(agent.provider, model: agent.model, effort: agent.effort, who: agent.name, catalogs: catalogs) {
            return issue
        }
        for route in agent.fallbackClis ?? [] {
            if let issue = problem(route.provider, model: route.model, effort: route.effort,
                                   who: "\(agent.name), CLI dự phòng", catalogs: catalogs) {
                return issue
            }
        }
        return nil
    }

    static func problem(_ runtime: Runtime, model: String?, effort: String?, who: String,
                        catalogs: [Runtime: CoreIPC.ModelCatalog]) -> String? {
        let model = model ?? "", effort = effort ?? ""
        guard !model.isEmpty else {
            return effort.isEmpty ? nil : "Model mặc định của CLI không chỉnh được effort (\(who))."
        }
        guard let catalog = catalogs[runtime] else { return nil }
        guard let option = catalog.option(id: model) else {
            return "“\(model)” (\(who)) không còn trong danh sách của \(DiscoveryText.provider(runtime))."
        }
        return option.allows(effort: effort) ? nil
            : "Effort “\(effort)” của \(who) không còn trong danh sách của model “\(model)”."
    }
}

extension CoreIPC {
    public struct ModelCatalog: Codable, Sendable, Equatable {
        public let provider: Runtime
        /// app-server, list_models, cli or none.
        public let source: String
        public let cliVersion: String
        public let scannedAt: Int64?
        public let models: [ModelOption]
        /// Empty, or a fixed code: timeout, output_limit, scan_failed, empty_catalog or not_installed.
        public let error: String

        public func option(id: String?) -> ModelOption? {
            guard let id, !id.isEmpty else { return nil }
            return models.first { $0.id == id }
        }
    }
}

extension RustCoreClient {
    /// Cores before the CLI catalog lack both methods; the app then keeps its older provider page.
    public static func supportsCLICheck(_ health: CoreIPC.Health) -> Bool { health.supports("v1.cli_status") }
    public static func supportsModelCatalog(_ health: CoreIPC.Health) -> Bool { health.supports("v1.models") }
    public var supportsCLICheck: Bool { Self.supportsCLICheck(health) }
    public var supportsModelCatalog: Bool { Self.supportsModelCatalog(health) }

    struct CLIStatusQuery: Encodable, Sendable { let refresh: Bool }
    struct ModelsQuery: Encodable, Sendable { let provider: Runtime; let refresh: Bool }

    /// The last saved check, or with `refresh` a new check of every CLI (up to about 15 s).
    public func cliStatus(refresh: Bool) async throws -> CoreIPC.CLIStatusReport {
        try await call("v1.cli_status", CLIStatusQuery(refresh: refresh))
    }

    /// One CLI's catalog: cached, or scanned when asked, when the CLI changed version or after a day.
    public func models(provider: Runtime, refresh: Bool) async throws -> CoreIPC.ModelCatalog {
        let catalog: CoreIPC.ModelCatalog = try await call("v1.models", ModelsQuery(provider: provider, refresh: refresh))
        guard catalog.provider == provider else { throw IPCError.invalidResponse }
        return catalog
    }
}
