import Foundation

/// Where a list conversation's stored title (`Conversation.displayName`) came
/// from, stored as its raw value in `Conversation.displayNameSource`
/// (model 12). Only list conversations carry one; every other conversation's
/// title is re-derived from its participants and leaves it nil.
///
/// It exists so the single-sender upgrade can be undone. Before model 12 a
/// list whose bare List-Id title had been upgraded to its one sender's From
/// name could no longer be told from a human List-Id phrase, so when a second
/// person posted the first poster's name stayed the title for good (a Google
/// Group titled "Paul Baumgart" after three people had posted).
///
/// A nil source on a list conversation is a row stored before model 12 that
/// the per-launch repair has not classified yet
/// (`ConversationRollupUpdater.classifyListConversationTitleSources`).
enum ConversationDisplayNameSource: String, Sendable {
    /// The List-Id header's display phrase, as `ParsedListId` sanitized it at
    /// creation. The single-sender rule never replaces it. A later
    /// `ParsedListId` heuristic that reads it as machine metadata still can,
    /// as before. A pre-model-12 title the repair could not trace to a sender
    /// is classified here too: it is kept, as it was before.
    case listPhrase
    /// The normalized List-Id itself, the placeholder for a header with no
    /// usable phrase, which the single-sender rule may upgrade.
    case listId
    /// The From name of the list's one distinct non-self sender (the
    /// newsletter rule: "TBPN" instead of `tbpn.mail.beehiiv.com`). It
    /// follows that sender's name while every non-self sender goes by one
    /// name (a newsletter may post from a second address under its brand),
    /// and goes back to the List-Id once senders under two names post. Where
    /// that List-Id is a machine token (`ParsedListId.isMachineToken`), it is
    /// the name of the sender who posts most instead.
    case singleSender
}
