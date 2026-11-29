import Foundation

/// The foreground left the store unopened because a migration would start below the free
/// space it needs (`StoreMigrationSpaceFloor`). Nothing was loaded or changed: the launch
/// screen asks for the shortfall, and the launch loop's next attempt reads the space again.
struct StoreMigrationSpaceRefusal: LocalizedError, Equatable, Sendable {
    let requiredBytes: Int64
    let availableBytes: Int64

    /// How much more space the migration needs.
    var shortfallBytes: Int64 {
        max(requiredBytes - availableBytes, 0)
    }

    var errorDescription: String? {
        "There is not enough storage to update the mailbox"
    }
}
