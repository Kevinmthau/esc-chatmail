import CoreData
import XCTest
@testable import esc_chatmail

/// The archive-model migration is deleted (architecture review 2026-11,
/// invariant-enforcement#6). It ran first in `DataCleanupService.runFullCleanup`
/// behind `hasDoneArchiveModelMigrationV1`, and only the first initial sync
/// runs that, before anything is stored, so it only ever latched on an empty
/// store. On a populated store it set `archivedAt` on every conversation with
/// no INBOX mail: every chat the user had only written to, because a send
/// never sets `hasInbox`.
final class ArchiveModelMigrationRetirementTests: XCTestCase {
    private static let me = "me@example.com"
    private var stack: TestCoreDataStack!
    private var coreDataStack: CoreDataStack!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        coreDataStack = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
    }

    override func tearDown() {
        coreDataStack = nil
        stack = nil
        super.tearDown()
    }

    /// A full cleanup on a populated store, with the migration's flag never
    /// set, leaves a sent-only chat unarchived.
    ///
    /// Revert-check: the `migrateConversationsToArchiveModel` call that opened
    /// `runFullCleanup`'s hold. Put it back and the chat is archived.
    func testRunFullCleanup_populatedStore_leavesASentOnlyChatUnarchived() async throws {
        let context = stack.newBackgroundContext()
        let conversationID = try context.performAndWait {
            let me = PersonBuilder().withEmail(Self.me).build(in: context)
            let bob = PersonBuilder().withEmail("bob@example.com").build(in: context)
            let conversation = ConversationBuilder()
                .withParticipantHash(calculateParticipantHash(from: ["bob@example.com"]))
                .visible()
                .recentlyActive()
                .hasInboxMessages(false)
                .build(in: context)
            for (person, role) in [(me, ParticipantRole.me), (bob, .normal)] {
                let participant = context.insertTestObject(ConversationParticipant.self)
                participant.id = UUID()
                participant.role = role.rawValue
                participant.person = person
                participant.conversation = conversation
            }
            MessageBuilder()
                .withId("sent-only")
                .fromMe()
                .inConversation(conversation)
                .build(in: context)
            try context.save()
            return conversation.objectID
        }
        let flags = InMemoryMigrationFlagStore()
        flags.set(true, forKey: DataCleanupService.participantSetSplitMigrationKey)
        flags.set(true, forKey: DataCleanupService.rfc2047HeaderTextRepairKey)
        XCTAssertFalse(flags.bool(forKey: "hasDoneArchiveModelMigrationV1"))
        let service = DataCleanupService(
            coreDataStack: coreDataStack,
            conversationManager: ConversationManager(currentUserEmail: { Self.me }),
            conversationMutationSerializer: ConversationRollupMutationSerializer(),
            migrationFlags: flags,
            identityAliasProvider: { _ in [Self.me] }
        )

        await service.runFullCleanup(in: stack.newBackgroundContext())

        let reader = stack.newBackgroundContext()
        let archivedAt: Date? = try reader.performAndWait {
            try XCTUnwrap(reader.existingObject(with: conversationID) as? Conversation).archivedAt
        }
        XCTAssertNil(archivedAt, "A full cleanup archived a sent-only chat")
        XCTAssertFalse(flags.bool(forKey: "hasDoneArchiveModelMigrationV1"))
    }

    /// Revert-check: restoring `migrateConversationsToArchiveModel` in
    /// `DataCleanupService+Migration.swift`.
    func testNoAppFile_definesOrCallsTheArchiveModelMigration() throws {
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            let source = try repositorySource(path)
            XCTAssertFalse(source.contains("migrateConversationsToArchiveModel"), path)
        }
    }
}
