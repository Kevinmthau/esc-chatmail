#if os(iOS)
import Foundation
import BackgroundTasks
@testable import esc_chatmail

/// Records what a `BackgroundTaskRegistry` hands to its `BGTaskScheduler`
/// seams, and builds registries wired to itself. The real scheduler cannot
/// back hosted unit tests: the host app already registered every identifier
/// at launch, re-registering one is an Apple assertion failure that aborts
/// the process, and the simulator rejects submits outright.
final class BackgroundTaskRegistrySchedulerSpy {
    var registeredIdentifiers: [String] = []
    var submittedRequests: [BGTaskRequest] = []
    var pendingIdentifiers: Set<String> = []
    var pendingFetchCount = 0
    var cancelledIdentifiers: [String] = []

    /// A registry whose four scheduler seams record into this spy.
    func makeRegistry(
        reportExpiry: @escaping @Sendable (String) -> Void = { _ in }
    ) -> BackgroundTaskRegistry {
        BackgroundTaskRegistry(
            registerLaunchHandler: { [self] identifier, _ in
                registeredIdentifiers.append(identifier)
            },
            submitTaskRequest: { [self] request in
                submittedRequests.append(request)
            },
            pendingTaskIdentifiers: { [self] in
                pendingFetchCount += 1
                return pendingIdentifiers
            },
            cancelPendingTaskRequest: { [self] identifier in
                cancelledIdentifiers.append(identifier)
            },
            reportExpiry: reportExpiry
        )
    }
}
#endif
