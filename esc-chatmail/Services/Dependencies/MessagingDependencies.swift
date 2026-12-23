struct MessagingDependencies {
    let makeMessageActions: @MainActor () -> MessageActions
    let makeOutboundMessageCoordinator: @MainActor () -> any OutboundMessageCoordinating
    let makeOutboundAttachmentContextBuilder: @MainActor () -> OutboundAttachmentContextBuilder
}
