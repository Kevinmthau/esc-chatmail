import Foundation

struct ContactSuggestion: Identifiable, Sendable, Equatable {
    struct ID: Hashable, Sendable {
        let cardIdentifier: String
        let email: String
    }

    let cardIdentifier: String
    let displayName: String
    let email: String
    let imageData: Data?
    var id: ID { ID(cardIdentifier: cardIdentifier, email: email) }
}
