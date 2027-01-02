import SwiftUI
import Combine
import CoreData

/// What a transcript row asks its chat to do: open a message in the reader, run a failed
/// send's recovery, record that its message was shown, or hear that its bubble has published
/// the echo of a sent reply. One for the chat's life: `ChatMessagesView` holds it as a
/// `StateObject`, made once, as its session is. It publishes no change of its own;
/// `ObservableObject` is only what lets the view keep it.
///
/// The rows' closures call this and capture nothing else of the chat. A bubble is `Equatable`
/// on its value inputs (`MessageBubbleInputs`), so a row whose inputs did not change keeps the
/// closures of an older pass of the transcript; through this object they still act on the
/// chat as it is when they are called. Everything it holds lives as long as the chat: the view
/// model, the reply field's focus (a `FocusState` binding and the Mac's bridge, both the chat
/// screen's own), and the presenter's reader opener, which reads the chat's view model when
/// called.
@MainActor
final class ChatTranscriptRowActions: ObservableObject {
    private let viewModel: ChatViewModel
    private let focus: ChatComposerFocus
    private let openFullMessageInReader: (NSManagedObjectID, EmailReaderOpenSource) -> Void
    private let lastViewedStamper: MessageLastViewedStamper

    init(
        viewModel: ChatViewModel,
        focus: ChatComposerFocus,
        openFullMessage: @escaping (NSManagedObjectID, EmailReaderOpenSource) -> Void,
        lastViewedStamper: MessageLastViewedStamper? = nil
    ) {
        self.viewModel = viewModel
        self.focus = focus
        self.openFullMessageInReader = openFullMessage
        self.lastViewedStamper = lastViewedStamper ?? .shared
    }

    /// Sent when a row's bubble has published Gmail's echo of a reply over the reply it showed
    /// (`noteSentReplyEchoContentPublished`). An event and not a call into the coordinator:
    /// the scroll that answers it takes the transcript's scroll proxy and message count as
    /// they are when it is heard, which a row's closure kept from an older pass does not have
    /// (`ChatMessagesView`'s `onReceive`).
    let sentReplyEchoContentPublications = PassthroughSubject<Void, Never>()

    /// A row's bubble has just published an echo's content where it showed the sent reply
    /// (`MessageBubble.onSentReplyEchoContentPublished`).
    func noteSentReplyEchoContentPublished() {
        sentReplyEchoContentPublications.send()
    }

    /// A row's view entered the transcript: its message counts as shown
    /// (`Message.lastViewedAt`). Called from the row's `onAppear`.
    func noteRowShown(_ messageObjectID: NSManagedObjectID) {
        lastViewedStamper.noteShown(messageObjectID)
    }

    func openFullMessage(_ messageObjectID: NSManagedObjectID, source: EmailReaderOpenSource) {
        openFullMessageInReader(messageObjectID, source)
    }

    /// The one route from a failed-send affordance (long-press menu, or the bubble's recovery
    /// dialog) into the view model's existing recovery paths. Neither adds a send path: Edit and
    /// Resend only refills the composer, and Check Delivery only re-reads Gmail.
    func performSendRecovery(
        _ action: FailedSendRecoveryPolicy.Action,
        messageObjectID: NSManagedObjectID
    ) {
        switch action {
        case .editAndResend:
            if viewModel.editFailedReply(messageObjectID: messageObjectID), viewModel.destination == nil {
                focus.wrappedValue = true
            }
        case .checkDelivery:
            viewModel.checkReplyDelivery(messageObjectID: messageObjectID)
        }
    }
}
