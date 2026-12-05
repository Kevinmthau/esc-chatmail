import Foundation

/// Holds stable services for the destination. ContentView recreates the list across
/// sign-out/sign-in, so these references never outlive their account.
@MainActor
final class ConversationListChatDestination {
    let deps: Dependencies
    let chatDependencies: ChatDependencies

    init(deps: Dependencies) {
        self.deps = deps
        self.chatDependencies = deps.makeChatDependencies()
    }
}
