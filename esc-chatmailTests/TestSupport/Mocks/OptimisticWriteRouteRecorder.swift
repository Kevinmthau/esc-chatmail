import Foundation
@testable import esc_chatmail

/// Records the route each optimistic send took (`GmailSendService.optimisticWriteRoute`). It
/// answers the app's policy unless a test forces one route for every send.
@MainActor
final class OptimisticWriteRouteRecorder {
    private(set) var routes: [OptimisticSendWriteRoute] = []
    private let forced: OptimisticSendWriteRoute?

    init(forcing forced: OptimisticSendWriteRoute? = nil) {
        self.forced = forced
    }

    func route(for inputs: OptimisticSendWriteRouteInputs) -> OptimisticSendWriteRoute {
        let route = forced ?? OptimisticSendWriteRoutePolicy.route(for: inputs)
        routes.append(route)
        return route
    }
}
