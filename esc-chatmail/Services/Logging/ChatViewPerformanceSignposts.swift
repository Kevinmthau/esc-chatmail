import Foundation
import os.log

enum ChatViewPerformanceSignposts {
    struct Interval {
        fileprivate let id: OSSignpostID
    }

    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "com.esc.inboxchat",
        category: .pointsOfInterest
    )

    static func beginInitialLoad(conversationID: String) -> Interval {
        let interval = Interval(id: OSSignpostID(log: log))
        os_signpost(
            .begin,
            log: log,
            name: "ChatInitialLoad",
            signpostID: interval.id,
            "conversation=%{public}@",
            conversationID
        )
        return interval
    }

    static func endInitialLoad(
        _ interval: Interval,
        conversationID: String,
        outcome: String,
        visibleRowCount: Int,
        totalCount: Int
    ) {
        os_signpost(
            .end,
            log: log,
            name: "ChatInitialLoad",
            signpostID: interval.id,
            "conversation=%{public}@ outcome=%{public}@ visible=%d total=%d",
            conversationID,
            outcome,
            visibleRowCount,
            totalCount
        )
    }

    static func firstRowsResolved(conversationID: String, count: Int) {
        os_signpost(
            .event,
            log: log,
            name: "ChatFirstRowsResolved",
            "conversation=%{public}@ count=%d",
            conversationID,
            count
        )
    }

    static func bottomAnchorVisible(conversationID: String) {
        os_signpost(
            .event,
            log: log,
            name: "ChatBottomAnchorVisible",
            "conversation=%{public}@",
            conversationID
        )
    }

    static func revealOutcome(conversationID: String, outcome: ChatMessagesCoordinator.InitialRevealOutcome) {
        let name: String
        let nudges: Int
        switch outcome {
        case .confirmed(let count): name = "confirmed"; nudges = count
        case .timeLimitReached: name = "timeLimitReached"; nudges = 0
        case .attemptsExhausted: name = "attemptsExhausted"; nudges = 0
        case .watchdog: name = "watchdog"; nudges = 0
        case .userScroll: name = "userScroll"; nudges = 0
        case .emptyConversation: name = "emptyConversation"; nudges = 0
        case .revealedAtTop: name = "revealedAtTop"; nudges = 0
        }
        os_signpost(.event, log: log, name: "ChatRevealOutcome",
                    "conversation=%{public}@ outcome=%{public}@ nudges=%d", conversationID, name, nudges)
    }

    static func contentReady(conversationID: String) {
        os_signpost(
            .event,
            log: log,
            name: "ChatContentReady",
            "conversation=%{public}@",
            conversationID
        )
    }
}
