import XCTest
import Contacts
@testable import esc_chatmail

final class ContactsResolverTests: XCTestCase {
    func testCreateMatchUsesOrganizationNameWhenFullNameIsUnavailable() async {
        let contact = CNMutableContact()
        contact.organizationName = "Gables Station"
        contact.emailAddresses = [
            CNLabeledValue(label: CNLabelWork, value: "announcements@gables.example" as NSString)
        ]

        let match = await ContactsResolver.shared.createMatch(
            from: contact.copy() as! CNContact,
            email: "announcements@gables.example"
        )

        XCTAssertEqual(match.displayName, "Gables Station")
    }

    func testLookupAtNotDeterminedReturnsNilWithoutPresentingThePrompt() async {
        let authState = AuthorizationStateBox(.notDetermined)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                return true
            }
        )

        let match = await resolver.lookup(email: "someone@example.com")

        XCTAssertNil(match)
        XCTAssertEqual(authState.requestCount, 0)
    }

    func testEnsureAuthorizationThrowsNotDeterminedInsteadOfRequesting() async {
        let authState = AuthorizationStateBox(.notDetermined)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                return true
            }
        )

        do {
            try await resolver.ensureAuthorization()
            XCTFail("Expected accessNotDetermined")
        } catch {
            guard case ContactsError.accessNotDetermined = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        XCTAssertEqual(authState.requestCount, 0)
    }

    func testRequestAccessIfNeededDeduplicatesConcurrentCallers() async {
        let authState = AuthorizationStateBox(.notDetermined)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                // Hold the request open long enough for the other callers to pile in.
                try? await Task.sleep(nanoseconds: 100_000_000)
                authState.set(.authorized)
                return true
            }
        )

        let statuses = await withTaskGroup(of: CNAuthorizationStatus.self) { group in
            for _ in 0..<5 {
                group.addTask { await resolver.requestAccessIfNeeded() }
            }
            return await group.reduce(into: [CNAuthorizationStatus]()) { $0.append($1) }
        }

        XCTAssertEqual(authState.requestCount, 1)
        XCTAssertEqual(statuses, Array(repeating: .authorized, count: 5))
    }

    func testRequestAccessIfNeededSkipsRequestWhenAlreadyDetermined() async {
        let authState = AuthorizationStateBox(.denied)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                return true
            }
        )

        let status = await resolver.requestAccessIfNeeded()

        XCTAssertEqual(status, .denied)
        XCTAssertEqual(authState.requestCount, 0)
    }

    // MARK: - A lookup only reads (architecture review 2026-11, contacts-person#4)

    /// After an edit of a contact, the edit's own invalidation tells the rows that show
    /// the address. That post was the cold lookup's, after it wrote the card's name into
    /// the Person row; a lookup writes nothing now.
    // Revert-check: `invalidatePersonCacheAndPost(emails:)` in `invalidateCache(for:)`
    // (no `.personDisplayInfoDidChange` names the address).
    func testInvalidateCache_postsTheAddressToTheRowsThatShowIt() async {
        let resolver = ContactsResolver(authorizationStatusProvider: { .authorized })
        let posted = expectation(forNotification: .personDisplayInfoDidChange, object: nil) { notification in
            PersonDisplayInfoChangeNotification.emails(from: notification).contains("edited.friend@example.com")
        }

        await resolver.invalidateCache(for: "Edited.Friend@example.com")

        await fulfillment(of: [posted], timeout: 2.0)
    }

    /// A lookup writes no Person row and no avatar file: no file of the resolver reaches
    /// Core Data. Until 2026-11-28 a cold match overwrote `Person.displayName` with the
    /// card's name, against the header ranking the sync writers apply, and wrote the
    /// card's photo to a file named in `Person.avatarURL`.
    // Revert-check: putting back `ContactPersistenceService.swift` (its `import CoreData`
    // and `updatePerson`) and its call in `lookup`.
    func testResolverFiles_reachNoCoreData() throws {
        let resolverFiles = try repositorySwiftFilePaths(under: "esc-chatmail/Services/Contacts")
            .filter { path in
                let text = (try? repositorySource(path)) ?? ""
                return text.contains("actor ContactsResolver") || text.contains("extension ContactsResolver")
            }
        XCTAssertTrue(resolverFiles.contains("esc-chatmail/Services/Contacts/ContactsResolver.swift"))
        for path in resolverFiles {
            let text = try repositorySource(path)
            XCTAssertFalse(text.contains("import CoreData"), path)
            XCTAssertFalse(text.contains("updatePerson("), path)
            XCTAssertFalse(text.contains("newBackgroundContext"), path)
        }
    }
}

/// Synchronous authorization-state holder for the resolver's testing seams
/// (the status provider is a sync closure, so actor state can't back it).
private final class AuthorizationStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _status: CNAuthorizationStatus
    private var _requestCount = 0

    init(_ status: CNAuthorizationStatus) {
        _status = status
    }

    var status: CNAuthorizationStatus {
        lock.withLock { _status }
    }

    var requestCount: Int {
        lock.withLock { _requestCount }
    }

    func set(_ status: CNAuthorizationStatus) {
        lock.withLock { _status = status }
    }

    func recordRequest() {
        lock.withLock { _requestCount += 1 }
    }
}
