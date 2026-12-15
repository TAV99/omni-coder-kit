/// Readiness of one runtime on this machine.
public struct ProviderStatus: Codable, Sendable, Equatable {
    public var runtime: Runtime
    public var installed: Bool
    public var authenticated: Bool
    public var modelsAvailable: Int
    public var modelsTotal: Int
    public var paidAPIEnabled: Bool
    public var quota: Quota

    public init(runtime: Runtime, installed: Bool, authenticated: Bool, modelsAvailable: Int, modelsTotal: Int, paidAPIEnabled: Bool, quota: Quota) {
        self.runtime = runtime
        self.installed = installed
        self.authenticated = authenticated
        self.modelsAvailable = modelsAvailable
        self.modelsTotal = modelsTotal
        self.paidAPIEnabled = paidAPIEnabled
        self.quota = quota
    }
}
