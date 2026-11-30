import CoreData

/// The record's send state, read and written through `OutboundSendRecordState`
/// (architecture review 2026-11, outbound-and-actions#6). Nothing outside this
/// file and `OutboundSendRecordState.swift` reads the remote columns or the
/// marker strings: `OutboundSendRecordStateTests.testRemoteColumnsAndMarkerStrings_appearOnlyInTheDecoderFiles` pins it.
extension OutboundSendMutationRecord {
    /// The record's state, read from both remote columns.
    var recordState: OutboundSendRecordState {
        OutboundSendRecordState(messageID: remoteCommittedMessageId, threadID: remoteCommittedThreadId)
    }

    /// The marker in the message-ID column, whatever the thread column holds.
    /// The readers that match a column of markers, not a whole state, ask
    /// this (sync's echo match, history's excluded-echo admission).
    var localMarker: OutboundSendRecordState.Marker? {
        OutboundSendRecordState.Marker(storedValue: remoteCommittedMessageId)
    }

    /// The Gmail message ID in the message-ID column: nil where the column is nil
    /// or holds a marker. An empty column reads as empty, as the raw read did.
    var remoteCommittedGmailMessageID: String? {
        localMarker == nil ? remoteCommittedMessageId : nil
    }

    /// Stores `marker` with no thread ID.
    func storeLocalMarker(_ marker: OutboundSendRecordState.Marker) {
        remoteCommittedMessageId = marker.storedValue
        remoteCommittedThreadId = nil
    }

    /// Stores Gmail's answer to the send.
    func storeCommittedSend(_ result: GmailSendService.SendResult) {
        remoteCommittedMessageId = result.messageId
        remoteCommittedThreadId = result.threadId
    }
}
