import Foundation
import Testing
@testable import OmniCore

/// Offline contract tests for `v1.cli_status`, `v1.models` and the effort field.
@Suite struct CLICatalogTests {
    private let decoder = RPC.decoder()

    private func encodeJSON(_ value: some Encodable) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONSerialization.jsonObject(with: encoder.encode(value)) as! [String: Any]
    }

    @Test func eachCatalogMethodIsGatedSeparately() throws {
        func health(_ methods: [String]) throws -> CoreIPC.Health {
            let list = methods.map { #""\#($0)""# }.joined(separator: ",")
            return try decoder.decode(CoreIPC.Health.self, from: Data(
                #"{"protocol":1,"pid":7,"running":0,"version":"0.1.0","methods":[\#(list)]}"#.utf8))
        }
        let old = try health(["v1.providers"])
        #expect(!RustCoreClient.supportsCLICheck(old) && !RustCoreClient.supportsModelCatalog(old))
        let both = try health(["v1.cli_status", "v1.models"])
        #expect(RustCoreClient.supportsCLICheck(both) && RustCoreClient.supportsModelCatalog(both))
        #expect(!RustCoreClient.supportsModelCatalog(try health(["v1.cli_status"])))
    }

    @Test func statusReportDecodesEveryState() throws {
        let json = #"""
        {"has_checked":true,"checked_at":1797700000,"rows":[
         {"provider":"codex","state":"ready","version":"codex-cli 0.169.0","executable":"/opt/bin/codex","worker_pin_eligible":true,"reason":"","sign_in_command":["codex","login"]},
         {"provider":"claude","state":"signed_out","version":"2.1.353","worker_pin_eligible":false,"reason":"","sign_in_command":["claude","auth","login"]},
         {"provider":"agy","state":"not_installed","version":"","worker_pin_eligible":false,"reason":"","sign_in_command":["agy","login"]}]}
        """#
        let report = try decoder.decode(CoreIPC.CLIStatusReport.self, from: Data(json.utf8))
        #expect(report.hasChecked)
        #expect(report.row(.codex)?.state == .ready)
        #expect(report.row(.codex)?.executable == "/opt/bin/codex")
        #expect(report.row(.claude)?.state == .signedOut)
        #expect(report.row(.claude)?.signInCommand == ["claude", "auth", "login"])
        #expect(report.row(.agy)?.state == .notInstalled)
        let future = #"{"provider":"codex","state":"rate_limited","version":"","worker_pin_eligible":false,"reason":"x","sign_in_command":[]}"#
        #expect(try decoder.decode(CoreIPC.CLIStatus.self, from: Data(future.utf8)).state == .unknown)
        let first = try decoder.decode(CoreIPC.CLIStatusReport.self,
                                       from: Data(#"{"has_checked":false,"checked_at":null,"rows":[]}"#.utf8))
        #expect(!first.hasChecked && first.rows.isEmpty)
    }

    @Test func catalogDecodesRowsAndFindsOptions() throws {
        let json = #"""
        {"provider":"claude","source":"list_models","cli_version":"2.1.353","scanned_at":1797700000,"error":"",
         "models":[{"id":"opus","label":"Opus","is_default":true,"resolved_model":"claude-opus-5-5","efforts":["low","high"],"default_effort":""},
                   {"id":"sonnet","label":"Sonnet","is_default":false,"resolved_model":"claude-sonnet-5-5","efforts":[],"default_effort":""}]}
        """#
        let catalog = try decoder.decode(CoreIPC.ModelCatalog.self, from: Data(json.utf8))
        #expect(catalog.provider == .claude)
        #expect(catalog.option(id: "opus")?.resolvedModel == "claude-opus-5-5")
        #expect(catalog.option(id: nil) == nil)
        #expect(catalog.option(id: "") == nil)
        #expect(catalog.option(id: "haiku") == nil)
        let empty = try decoder.decode(CoreIPC.ModelCatalog.self, from: Data(
            #"{"provider":"agy","source":"none","cli_version":"","scanned_at":null,"models":[],"error":"not_installed"}"#.utf8))
        #expect(empty.models.isEmpty && empty.error == "not_installed")
    }

    @Test func effortIsKeptOnlyWhenTheNewModelAllowsIt() {
        let opus = CoreIPC.ModelOption(id: "opus", label: "Opus", efforts: ["low", "high"])
        let sonnet = CoreIPC.ModelOption(id: "sonnet", label: "Sonnet", efforts: [])
        let flash = CoreIPC.ModelOption(id: "gemini-3.8-flash-high", label: "Flash", efforts: ["high"], defaultEffort: "high")
        #expect(opus.allows(effort: "high"))
        #expect(opus.allows(effort: nil) && opus.allows(effort: ""))
        #expect(!opus.allows(effort: "max"))
        #expect(!sonnet.allows(effort: "low"))
        #expect(CoreIPC.ModelOption.keptEffort("high", newModel: opus) == "high")
        #expect(CoreIPC.ModelOption.keptEffort("max", newModel: opus) == nil)
        #expect(CoreIPC.ModelOption.keptEffort("high", newModel: sonnet) == nil)
        #expect(CoreIPC.ModelOption.keptEffort("high", newModel: nil) == nil, "the CLI default takes no effort")
        #expect(flash.fixedEffort == "high")
        #expect(opus.fixedEffort == nil)
    }

    @Test func agentEffortRoundTripsAndStaysOffTheWireWhenUnset() throws {
        var agent = CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex)
        #expect(try encodeJSON(agent)["effort"] == nil)
        agent.model = "gpt-6.1-sol"
        agent.effort = "high"
        let wire = try encodeJSON(agent)
        #expect(wire["effort"] as? String == "high")
        let decoded = try decoder.decode(CoreIPC.Agent.self, from: JSONSerialization.data(withJSONObject: wire))
        #expect(decoded.effort == "high")
        let old = try decoder.decode(CoreIPC.Agent.self, from: Data(
            #"{"name":"Lead","role":"lead","provider":"codex","permission":"prompt","connection":"cli"}"#.utf8))
        #expect(old.effort == nil)
        #expect(try encodeJSON(CoreIPC.FallbackCLI(provider: .claude, model: "opus", effort: "low"))["effort"] as? String == "low")
    }

    @Test func leadKeepsProviderModelAndEffort() {
        var lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex)
        lead.model = "gpt-6.1-sol"
        let requirement = CoreIPC.LeadRequirement(provider: .codex, model: "gpt-6.1-sol", effort: "high")
        #expect(!lead.keeps(requirement))
        lead.effort = "high"
        #expect(lead.keeps(requirement))
        #expect(CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex).keeps(.init(provider: .codex, model: "")))
        #expect(DiscoveryText.leadRequirement(requirement).contains("effort “high”"))
        #expect(!DiscoveryText.leadRequirement(.init(provider: .codex, model: "")).contains("effort"))
    }

    @Test func openParamsSendEffortOnlyWhenChosen() throws {
        let plain = RustCoreClient.DiscoveryOpenParams(project: "/p", provider: .codex, model: nil, effort: nil, key: "k")
        #expect(Set(try encodeJSON(plain).keys) == ["project", "provider", "key"])
        let chosen = RustCoreClient.DiscoveryOpenParams(project: "/p", provider: .codex, model: "gpt-6.1-sol", effort: "high", key: "k")
        #expect(try encodeJSON(chosen)["effort"] as? String == "high")
    }

    @Test func catalogErrorsReadInVietnamese() {
        #expect(DiscoveryText.catalogIssue("Unknown model for Backend: claude haiku")
                == "Model “haiku” của Backend không có trong danh sách model của Claude Code. Mở Cài đặt › CLI và model để quét lại rồi chọn model trong danh sách.")
        #expect(DiscoveryText.catalogIssue("Unsupported effort for Lead: opus max")
                == "Effort “max” không dùng được với model “opus” của Lead.")
        #expect(DiscoveryText.catalogIssue("Unsupported effort for Lead: default high")
                == "Model mặc định của CLI không chỉnh được effort (Lead).")
        #expect(DiscoveryText.catalogIssue("Some other error") == nil)
    }

    private func catalog(_ runtime: Runtime, _ models: [CoreIPC.ModelOption], error: String = "") -> CoreIPC.ModelCatalog {
        .init(provider: runtime, source: "cli", cliVersion: "1", scannedAt: 1, models: models, error: error)
    }

    @Test func presetChoicesAreCheckedAgainstLoadedCatalogs() {
        let opus = CoreIPC.ModelOption(id: "opus", label: "Opus", efforts: ["low", "high"])
        let catalogs: [Runtime: CoreIPC.ModelCatalog] = [.claude: catalog(.claude, [opus]),
                                                         .agy: catalog(.agy, [], error: "not_installed")]
        var lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: .claude)
        #expect(CoreIPC.ModelOption.problem(lead, catalogs: catalogs) == nil, "the CLI default needs no catalog")
        lead.model = "opus"
        lead.effort = "high"
        #expect(CoreIPC.ModelOption.problem(lead, catalogs: catalogs) == nil)
        lead.effort = "max"
        #expect(CoreIPC.ModelOption.problem(lead, catalogs: catalogs)
                == "Effort “max” của Lead không còn trong danh sách của model “opus”.")
        lead.effort = nil
        lead.model = "haiku"
        #expect(CoreIPC.ModelOption.problem(lead, catalogs: catalogs)
                == "“haiku” (Lead) không còn trong danh sách của Claude Code.")
        lead.model = nil
        lead.effort = "low"
        #expect(CoreIPC.ModelOption.problem(lead, catalogs: catalogs)
                == "Model mặc định của CLI không chỉnh được effort (Lead).")
        lead.effort = nil
        lead.fallbackClis = [CoreIPC.FallbackCLI(provider: .agy, model: "gemini-pro")]
        #expect(CoreIPC.ModelOption.problem(lead, catalogs: catalogs)
                == "“gemini-pro” (Lead, CLI dự phòng) không còn trong danh sách của Antigravity CLI.")
        lead.fallbackClis = [CoreIPC.FallbackCLI(provider: .codex, model: "gpt-x")]
        #expect(CoreIPC.ModelOption.problem(lead, catalogs: catalogs) == nil, "an unloaded catalog is left to Core")
    }

    @MainActor @Test func discoveryRefusalsReadInVietnamese() {
        #expect(DiscoverySession.remoteMessage("Unknown model for Lead: claude haiku")
                == DiscoveryText.catalogIssue("Unknown model for Lead: claude haiku"))
        #expect(DiscoverySession.remoteMessage("Preset must retain the discovery Lead provider, model and effort")
                == "Lead của preset phải giữ đúng CLI, model và effort của hội thoại.")
    }

    @Test func agentLineNamesCLIModelAndEffort() {
        var agent = CoreIPC.Agent(name: "Lead", role: .lead, provider: .claude)
        #expect(DiscoveryText.agentLine(agent) == "Claude Code")
        agent.model = "opus"
        #expect(DiscoveryText.agentLine(agent) == "Claude Code · opus")
        agent.effort = "high"
        #expect(DiscoveryText.agentLine(agent) == "Claude Code · opus (high)")
    }

    @Test func leadLineAndThreadListCarryTheEffort() throws {
        #expect(DiscoveryText.leadLine(.init(provider: .codex, model: "")) == "Codex CLI")
        #expect(DiscoveryText.leadLine(.init(provider: .codex, model: "gpt-6.1-sol", effort: "high"))
                == "Codex CLI · gpt-6.1-sol (high)")
        let item = try decoder.decode([CoreIPC.DiscoveryThreadSummary].self, from: Data(
            #"[{"thread":1,"version":0,"provider":"codex","model":"m","effort":"high","title":null,"archived":false},{"thread":2,"version":0,"provider":"claude","model":"","title":null,"archived":false}]"#.utf8))
        #expect(item[0].leadRequirement == .init(provider: .codex, model: "m", effort: "high"))
        #expect(item[1].leadRequirement == .init(provider: .claude, model: ""))
    }
}

@Test func deliveryRequiresReadySelectedEvidenceAndNeverEncodesConsent() throws {
    let row = #"{"id":1,"state":"ready","status":"awaiting_human","project":"/repo","head":"base","branch":"local","digest":"reviewed","tested_digest":"tested","can_commit":true}"#
    func plan(_ text: String) throws -> CoreIPC.LocalDelivery? {
        try CoreIPC.LocalDelivery(RPC.decoder().decode(CoreIPC.GitStatus.self, from: Data(text.utf8)))
    }
    let ready = try #require(try plan(row))
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let fields = try #require(JSONSerialization.jsonObject(with: encoder.encode(ready)) as? [String: Any])
    #expect(Set(fields.keys) == ["id", "head", "branch", "project", "digest", "tested_digest"])
    #expect(try plan(row.replacingOccurrences(of: "ready", with: "stale")) == nil)
    #expect(try plan(row.replacingOccurrences(of: "tested_digest", with: "missing")) == nil)
    #expect(try plan(row.replacingOccurrences(of: "true", with: "false")) == nil)
}
