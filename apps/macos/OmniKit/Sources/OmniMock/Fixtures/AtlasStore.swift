import Foundation
import OmniCore

/// Sample data for the Atlas Store project. Every value here is made up for the mock;
/// the UI labels it "dữ liệu mẫu" wherever it appears.
public enum AtlasStore {
    public static let projectID = "atlas-store"
    public static let projectName = "Atlas Store"
    public static let sampleLabel = "dữ liệu mẫu"
    public static let goal = "Thêm đăng nhập bằng Apple, giữ nguyên đăng nhập bằng email."
    public static let runID = "R1"

    /// 09:12 on 13 Dec 2026, Hanoi time: the canvas clock.
    public static let start = Date(timeIntervalSince1970: 1_797_127_920)

    public static func time(_ minutes: Double) -> Date {
        start.addingTimeInterval(minutes * 60)
    }

    public static func run(stage: Stage, planVersion: Int = 1) -> Run {
        Run(id: runID, projectID: projectID, goal: goal, mode: .real, stage: stage, planVersion: planVersion, startedAt: start, taskIDs: ["T1", "T2", "R"])
    }
}
