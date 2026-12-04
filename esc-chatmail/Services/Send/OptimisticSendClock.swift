import Foundation

/// The two readings an optimistic send's stamp starts from
/// (`OptimisticSendStampPolicy.startingNow(device:estimatedServer:)`): the device's time, and
/// Gmail's as this process last heard it. Read once per send, inside the cleanup-sensitive gate
/// and the anchored turns, before the transmission barrier: the estimate is never fed from the
/// messages.send response (`ServerClockEstimate`), and reading it there changes nothing about
/// the request. The message bubble also reads both for the sending grace period. Tests set both.
struct OptimisticSendClock: Sendable {
    var deviceNow: @Sendable () -> Date = { Date() }
    var estimatedServerNow: @Sendable () -> Date? = { ServerClockEstimate.shared.estimatedServerNow }
}
