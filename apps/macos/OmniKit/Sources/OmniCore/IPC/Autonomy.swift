import Foundation

// B1a: how much Core may decide by itself inside one run. Wire contract: native/IPC.md, "Autonomy profiles".
// Every profile still waits for the person at the plan and at the final candidate.

extension CoreIPC {
    public enum Autonomy: String, Codable, Sendable, CaseIterable {
        case strict, balanced
        case trustedLocal = "trusted_local"

        /// Core sends must-fix findings back by itself, up to its two rounds.
        public var corrects: Bool { self != .strict }
    }

    /// `v1.health.autonomy_capabilities`. Its version is independent of the protocol.
    public struct AutonomyCapabilities: Decodable, Sendable, Equatable {
        public static let supportedVersion = 1
        public let version: Int
        public let profiles: [String]?
        /// The person may choose the task for a finding that names none.
        public let assignFindings: Bool?
    }
}

extension CoreIPC.Health {
    public var canAssignFindings: Bool {
        autonomyCapabilities?.version == CoreIPC.AutonomyCapabilities.supportedVersion && autonomyCapabilities?.assignFindings == true
    }
}

extension CoreIPC.Gate {
    /// The findings the person may send to one task: its own, and any that name no task of the run.
    public func correctable(for taskID: String, tasks: Set<String>, canAssign: Bool) -> [CoreIPC.Issue] {
        guard kind == "correction" else { return [] }
        return (findings ?? []).filter {
            $0.taskId == taskID || (canAssign && tasks.contains(taskID) && !tasks.contains($0.taskId))
        }
    }
}

extension CoreIPC.ExecutionPolicy {
    /// The schedule the person set, if any, with the profile added. A profile alone uses the same isolated
    /// workspace every new run gets, so nothing else about the run changes.
    public static func composed(_ schedule: Self?, autonomy: CoreIPC.Autonomy?) -> Self? {
        guard let autonomy else { return schedule }
        var policy = schedule ?? .init(workerContext: .task, workspace: .isolated)
        policy.autonomy = autonomy
        return policy
    }

    /// The same policy without its profile, which the forms show on its own.
    public var withoutAutonomy: Self {
        var policy = self
        policy.autonomy = nil
        return policy
    }
}

/// The profile last chosen for a project. Kept in the app and sent with each run; Core decides for the run.
public enum AutonomyDefault {
    private static func key(_ project: String) -> String { "omni.native.autonomy." + project }

    /// A new project starts balanced. One that already has runs keeps its behaviour until the person picks.
    public static func start(project: String, isNew: Bool, offered: [CoreIPC.Autonomy],
                             in store: UserDefaults = .standard) -> CoreIPC.Autonomy? {
        let choice: CoreIPC.Autonomy? = if let saved = store.string(forKey: key(project)) {
            CoreIPC.Autonomy(rawValue: saved)
        } else {
            isNew ? .balanced : nil
        }
        return choice.flatMap { offered.contains($0) ? $0 : nil }
    }

    /// Nil is saved as a choice of its own.
    public static func save(_ autonomy: CoreIPC.Autonomy?, project: String, in store: UserDefaults = .standard) {
        store.set(autonomy?.rawValue ?? "", forKey: key(project))
    }
}

public enum AutonomyText {
    public static let title = "Mức tự chủ"
    public static let none = "Không đặt"
    public static let always = "Mức nào cũng chờ bạn duyệt kế hoạch và kết quả cuối."

    public static func name(_ autonomy: CoreIPC.Autonomy?) -> String {
        switch autonomy {
        case .strict: "Chặt"
        case .balanced: "Cân bằng"
        case .trustedLocal: "Tin cậy trên máy"
        case nil: none
        }
    }

    /// The gates the profile changes, in short. `replans` is false when this run is known never to change its graph.
    public static func detail(_ autonomy: CoreIPC.Autonomy?, replans: Bool) -> String {
        switch autonomy {
        case .strict: "Hỏi bạn khi worker lỗi và khi reviewer yêu cầu sửa. Lead được hỏi lại trước khi lập kế hoạch."
        case .balanced: "Core tự khôi phục worker lỗi và tự gửi sửa lỗi bắt buộc, tối đa 2 vòng, rồi mới hỏi bạn."
        case .trustedLocal: replans
            ? "Như Cân bằng. Nếu run cho đổi cấu trúc kế hoạch, Core tự chấp nhận khi không thêm quyền tệp hay đổi worker."
            : "Run này không cho đổi cấu trúc kế hoạch, nên mức này chạy như Cân bằng."
        case nil: "Core tự khôi phục worker lỗi và hỏi bạn mỗi khi reviewer yêu cầu sửa."
        }
    }

    public static func unsupported(_ autonomy: CoreIPC.Autonomy) -> String {
        "Core này chưa hỗ trợ mức tự chủ “\(name(autonomy))”. Chọn “\(none)” hoặc cập nhật Core."
    }
}
