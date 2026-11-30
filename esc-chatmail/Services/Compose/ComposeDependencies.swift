struct ComposeDependencies {
    let storage: StorageDependencies
    let messaging: MessagingDependencies
    let makeRecipientManager: @MainActor () -> RecipientManager
    let makeContactAutocompleteService: @MainActor () -> ContactAutocompleteService
    let makeComposeAttachmentManager: @MainActor () -> ComposeAttachmentManager
    /// The signed-in account's address, which a stored draft's writes compare with the one
    /// the sheet opened under (`ComposeViewModel`).
    let currentAccountEmail: @MainActor () -> String?
}
