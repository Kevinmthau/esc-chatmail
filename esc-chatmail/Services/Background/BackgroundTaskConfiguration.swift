import Foundation

/// Configuration for a background task
struct BackgroundTaskConfiguration {
    /// Unique identifier for the task
    let identifier: String

    /// Type of background task
    let taskType: TaskType

    /// How long to wait before first execution
    let interval: TimeInterval

    /// Whether the task requires network
    let requiresNetworkConnectivity: Bool

    /// Whether the task requires external power
    let requiresExternalPower: Bool

    /// Whether the registry submits the task again after each run (`BackgroundTaskRegistry
    /// .runTaskOperation`). False for a task submitted only while it has work, whose handler
    /// submits it again itself where it has more (`onDemandProcessing`). The Mac's
    /// `BackgroundActivityTaskRegistry` registers no such task.
    let reschedulesAfterEachRun: Bool

    /// Task types supported by iOS. The Mac's `BackgroundActivityTaskRegistry`
    /// runs both as `NSBackgroundActivityScheduler` activities.
    enum TaskType {
        case appRefresh
        case processing
    }

    // MARK: - Common Configurations

    /// Creates a daily processing task configuration
    static func dailyProcessing(
        identifier: String,
        requiresNetwork: Bool = false,
        requiresPower: Bool = false
    ) -> BackgroundTaskConfiguration {
        BackgroundTaskConfiguration(
            identifier: identifier,
            taskType: .processing,
            interval: 24 * 60 * 60,  // 1 day
            requiresNetworkConnectivity: requiresNetwork,
            requiresExternalPower: requiresPower,
            reschedulesAfterEachRun: true
        )
    }

    /// A processing task submitted only while it has work: the registry does not submit it
    /// again after a run, and its handler does so itself where work is left
    /// (`LaunchRepairBackgroundTask`).
    static func onDemandProcessing(
        identifier: String,
        interval: TimeInterval,
        requiresNetwork: Bool,
        requiresPower: Bool
    ) -> BackgroundTaskConfiguration {
        BackgroundTaskConfiguration(
            identifier: identifier,
            taskType: .processing,
            interval: interval,
            requiresNetworkConnectivity: requiresNetwork,
            requiresExternalPower: requiresPower,
            reschedulesAfterEachRun: false
        )
    }

    /// Creates an app refresh task configuration
    static func appRefresh(
        identifier: String,
        interval: TimeInterval = 15 * 60  // 15 minutes
    ) -> BackgroundTaskConfiguration {
        BackgroundTaskConfiguration(
            identifier: identifier,
            taskType: .appRefresh,
            interval: interval,
            requiresNetworkConnectivity: true,
            requiresExternalPower: false,
            reschedulesAfterEachRun: true
        )
    }
}
