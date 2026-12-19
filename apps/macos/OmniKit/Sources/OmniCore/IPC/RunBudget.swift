import Foundation

/// Run budget (native/LEAD-EXECUTION.md#run-budget): one reviewed allowance of model calls and
/// automatic retries shared by every dispatch of a run. Optional on the wire; omitted when disabled.
extension CoreIPC {
    /// `execution_policy.run_budget`. Both integers are required; zero retries is a real value.
    /// Decoding is strict, so a malformed stored budget never turns into a different one.
    public struct RunBudget: Codable, Sendable, Equatable {
        /// Core v1 bounds. A connection may advertise narrower ones.
        public static let callsRange = 1...1024
        public static let retriesRange = 0...1024

        public var maxCalls: Int
        public var maxAutoRetries: Int
        /// Fields this build does not know. Never encoded.
        public internal(set) var unrecognized: [String] = []

        enum CodingKeys: String, CodingKey, CaseIterable { case maxCalls, maxAutoRetries }

        public init(maxCalls: Int, maxAutoRetries: Int) {
            self.maxCalls = maxCalls
            self.maxAutoRetries = maxAutoRetries
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            maxCalls = try container.decode(Int.self, forKey: .maxCalls)
            maxAutoRetries = try container.decode(Int.self, forKey: .maxAutoRetries)
            unrecognized = try WireKeys.unrecognized(in: decoder, known: CodingKeys.allCases.map(\.stringValue))
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(maxCalls, forKey: .maxCalls)
            try container.encode(maxAutoRetries, forKey: .maxAutoRetries)
        }

        /// Core's static rules only. Advertised bounds are checked by `WorkerSupport`.
        public var isValid: Bool {
            unrecognized.isEmpty && Self.callsRange.contains(maxCalls) && Self.retriesRange.contains(maxAutoRetries)
        }

        /// A starting value for the opt-in, inside the connection's bounds.
        public static func suggested(calls: ClosedRange<Int>?, retries: ClosedRange<Int>?) -> RunBudget {
            RunBudget(maxCalls: calls.map { min(max(20, $0.lowerBound), $0.upperBound) } ?? 20,
                      maxAutoRetries: retries.map { min(max(1, $0.lowerBound), $0.upperBound) } ?? 1)
        }
    }

    /// `v1.health.run_budget_capabilities`. Its version is independent of the protocol.
    public struct RunBudgetCapabilities: Decodable, Sendable, Equatable {
        public static let supportedVersion = 1
        public let version: Int
        public let minCalls, maxCalls, minAutoRetries, maxAutoRetries: Int?

        public init(version: Int, minCalls: Int?, maxCalls: Int?, minAutoRetries: Int?, maxAutoRetries: Int?) {
            self.version = version
            self.minCalls = minCalls
            self.maxCalls = maxCalls
            self.minAutoRetries = minAutoRetries
            self.maxAutoRetries = maxAutoRetries
        }
    }

    /// `v1.execution_report.run_budget`: Core's own reservation counters for a budgeted run.
    /// Reservations include in-flight and interrupted calls, so they may exceed settled calls.
    public struct RunBudgetUsage: Decodable, Sendable, Equatable {
        public let callsReserved, remainingCalls: Int
        public let autoRetriesReserved, remainingAutoRetries: Int

        public init(callsReserved: Int, remainingCalls: Int, autoRetriesReserved: Int, remainingAutoRetries: Int) {
            self.callsReserved = callsReserved
            self.remainingCalls = remainingCalls
            self.autoRetriesReserved = autoRetriesReserved
            self.remainingAutoRetries = remainingAutoRetries
        }

        public var isCoherent: Bool {
            [callsReserved, remainingCalls, autoRetriesReserved, remainingAutoRetries].allSatisfy { $0 >= 0 }
        }

        /// Whether these counters belong to `budget`: reserved plus remaining equals each reviewed limit.
        public func matches(_ budget: RunBudget) -> Bool {
            // Bound untrusted counters before doing arithmetic on a persisted report.
            guard isCoherent, budget.isValid, callsReserved <= budget.maxCalls,
                  autoRetriesReserved <= budget.maxAutoRetries else { return false }
            return remainingCalls == budget.maxCalls - callsReserved
                && remainingAutoRetries == budget.maxAutoRetries - autoRetriesReserved
        }
    }
}

/// A JSON value shown verbatim in a refusal, so a budget this build cannot read stays visible.
struct LooseJSON: Decodable, CustomStringConvertible {
    let description: String

    init(from decoder: Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: WireKeys.Name.self) {
            let fields = keyed.allKeys.sorted { $0.stringValue < $1.stringValue }.map { key in
                "\(key.stringValue)=\((try? keyed.decode(LooseJSON.self, forKey: key))?.description ?? "?")"
            }
            description = "{" + fields.joined(separator: ", ") + "}"
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() { description = "null" }
        else if let value = try? single.decode(Bool.self) { description = String(value) }
        else if let value = try? single.decode(Int.self) { description = String(value) }
        else if let value = try? single.decode(Double.self) { description = String(value) }
        else if let value = try? single.decode(String.self) { description = "\"\(value)\"" }
        else { description = "?" }
    }
}

/// Vietnamese wording for the run budget: controls, evidence and the two local stop codes.
public enum RunBudgetText {
    public static let title = "Ngân sách toàn run"
    public static let callsLabel = "Tổng lượt gọi mô hình"
    public static let retriesLabel = "Số lần tự thử lại"

    public static func failure(_ code: String?) -> String? {
        switch code {
        case "run_call_limit":
            "Run đã dùng hết tổng lượt gọi mô hình bạn duyệt. Core dừng trước khi gửi thêm lượt gọi nào. Đây là giới hạn cục bộ của run, không phải hạn mức tài khoản, lỗi đăng nhập hay giới hạn công cụ worker. Kết quả của tác vụ đã xong vẫn được giữ. Muốn thêm lượt gọi, tạo run mới với giới hạn khác và duyệt lại; app không tự nâng."
        case "auto_retry_limit":
            "Run cần tự thử lại nhưng đã hết số lần tự thử lại bạn duyệt (có thể là 0). Core dừng thay vì tự lập lại kế hoạch, đổi CLI, chờ hạn mức hay tự sửa test. Đây là giới hạn cục bộ, không phải hạn mức tài khoản hay lỗi đăng nhập. Kết quả của tác vụ đã xong vẫn được giữ. Muốn cho phép thử lại, tạo run mới với giới hạn khác và duyệt lại."
        default: nil
        }
    }

    public static func reason(_ code: String) -> String? {
        switch code {
        case "run_call_limit": "Hết lượt gọi của run"
        case "auto_retry_limit": "Hết lượt tự thử lại"
        default: nil
        }
    }

    public static func retries(_ n: Int) -> String { n == 0 ? "0 (không tự thử lại)" : "\(n)" }

    /// Two summary rows with the exact integers.
    public static func rows(_ budget: CoreIPC.RunBudget?) -> [(String, String)] {
        guard let budget else { return [(title, "tắt")] }
        return [(callsLabel, "\(budget.maxCalls)"), (retriesLabel, retries(budget.maxAutoRetries))]
    }

    public static let scope = "Lập kế hoạch đã dùng lượt gọi trước khi bạn duyệt. Lead (cả trò chuyện và tham vấn), worker, mỗi lượt công cụ W5, lập lại kế hoạch, gộp và review dùng chung một hạn mức. Không tính chi phí trả tiền, thời gian, trao đổi Discovery trước run hay kiểm tra phiên bản cục bộ."

    public static let retryScope = "Mỗi lần tự khôi phục trừ một lượt: một cho mỗi tác vụ lỗi, một cho mỗi lần đổi CLI, một cho mỗi lần chờ hạn mức rồi thử lại, một cho mỗi vòng tự sửa sau build hoặc test lỗi. Lựa chọn của bạn không trừ lượt tự thử lại nhưng vẫn cần lượt gọi còn lại. Cho phép thử lại không cấp thêm lượt gọi."

    /// Shown with every reviewed budget: the count started before the plan gate.
    public static let planNote = "Lập kế hoạch dùng lượt gọi trước khi bạn duyệt, nên một phần ngân sách đã được giữ. Mọi lượt gọi mô hình của run, kể cả trò chuyện với Lead, dùng chung giới hạn này."

    public static let unsupported = "Core đang kết nối không công bố ngân sách toàn run (run_budget_capabilities v1). App giữ nguyên giới hạn bạn đã đặt và không gửi, duyệt hay chạy lại run này. Tắt ngân sách hoặc kết nối Core mới hơn."

    public static let rejected = "Core gửi thông tin ngân sách toàn run mà bản app này không đọc được. App giữ nguyên giới hạn bạn đã đặt và không gửi, duyệt hay chạy lại."
}
