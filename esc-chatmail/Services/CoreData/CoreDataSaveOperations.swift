import Foundation
import CoreData

extension CoreDataStack {
    /// Convenience method for saves that logs errors but doesn't throw
    /// Uses async perform to avoid blocking the main thread
    /// - Parameters:
    ///   - context: The managed object context to save
    ///   - caller: Optional identifier for debugging which code path called this
    /// - Returns: true if save succeeded or no changes were needed, false if save failed
    @discardableResult
    func saveIfNeeded(context: NSManagedObjectContext, caller: String = #function) -> Bool {
        // No `hasChanges` fast path before `performAndWait`: callers pass
        // background contexts from whatever thread they are on (the launch
        // repair passes call this off the main actor, through
        // `ConversationLaunchRepairCoordinator.saveOffMainActor`), and `hasChanges` on a
        // private-queue context is an off-queue access that traps under
        // `-com.apple.CoreData.ConcurrencyDebug 1`. The check below is the
        // same test, taken on the context's own queue.
        var saveSucceeded = false

        context.performAndWait {
            guard context.hasChanges else {
                saveSucceeded = true
                return
            }
            do {
                try context.save()
                saveSucceeded = true
            } catch let error as NSError {
                Log.error("Core Data save error in \(unredacted: caller): \(error: error)", category: .coreData)

                // Log additional details for debugging
                if let detailedErrors = error.userInfo[NSDetailedErrorsKey] as? [NSError] {
                    for detailedError in detailedErrors {
                        Log.debug("  - Detail: \(detailedError.localizedDescription)", category: .coreData)
                        if let validationObject = detailedError.userInfo[NSValidationObjectErrorKey] as? NSManagedObject {
                            Log.debug("    Object: \(validationObject.entity.name ?? "unknown")", category: .coreData)
                        }
                    }
                }

                // Attempt recovery for merge conflicts
                if error.code == NSManagedObjectMergeError || error.code == NSPersistentStoreSaveConflictsError {
                    context.rollback()
                    Log.warning("Rolled back context due to merge conflict", category: .coreData)
                }

                saveSucceeded = false
            }
        }

        return saveSucceeded
    }

    /// Async version of saveIfNeeded that returns success status via completion
    func saveIfNeededAsync(context: NSManagedObjectContext, caller: String = #function, completion: ((Bool) -> Void)? = nil) {
        // No `hasChanges` fast path outside `perform`, for the same
        // off-queue reason as `saveIfNeeded(context:caller:)` above.
        context.perform {
            guard context.hasChanges else {
                completion?(true)
                return
            }
            do {
                try context.save()
                completion?(true)
            } catch let error as NSError {
                Log.error("Core Data save error in \(unredacted: caller): \(error: error)", category: .coreData)

                // Log additional details for debugging
                if let detailedErrors = error.userInfo[NSDetailedErrorsKey] as? [NSError] {
                    for detailedError in detailedErrors {
                        Log.debug("  - Detail: \(detailedError.localizedDescription)", category: .coreData)
                    }
                }

                completion?(false)
            }
        }
    }

    func saveAsync(context: NSManagedObjectContext) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            context.perform {
                guard context.hasChanges else {
                    continuation.resume(returning: ())
                    return
                }
                do {
                    try context.save()
                    continuation.resume(returning: ())
                } catch {
                    Self.logSaveFailure(error)
                    continuation.resume(throwing: CoreDataError.saveFailed(error))
                }
            }
        }
    }

    /// Logs what a failed save names, at error level, so a save that keeps failing for a reason
    /// other than a full disk (a validation, a constraint, I/O) can be told apart in a Release
    /// log: each failure's entity, its validation key and its `domain#code` (architecture review
    /// 2026-11, observability-errors#4). Called inside the context's `perform`, the only place the
    /// validation object may be read: its entity's name, never its values. The validation value
    /// and anything else in the user info are never logged. At most `maximumLoggedSaveFailures`
    /// lines.
    static func logSaveFailure(_ error: Error) {
        for line in saveFailureDescriptions(error) {
            Log.error("Core Data save failed: \(unredacted: line)", category: .coreData)
        }
    }

    /// The lines `logSaveFailure` writes: `entity E, key K, domain#code` for each failure, and a
    /// count of those past the limit. Read on the context's queue.
    static func saveFailureDescriptions(_ error: Error) -> [String] {
        let nsError = error as NSError
        let failures = nsError.userInfo[NSDetailedErrorsKey] as? [NSError] ?? [nsError]
        var lines = failures.prefix(maximumLoggedSaveFailures).map { failure -> String in
            let entity = (failure.userInfo[NSValidationObjectErrorKey] as? NSManagedObject)?.entity.name ?? "-"
            let key = failure.userInfo[NSValidationKeyErrorKey] as? String ?? "-"
            return "entity \(entity), key \(key), \(failure.domain)#\(failure.code)"
        }
        if failures.count > maximumLoggedSaveFailures {
            lines.append("\(failures.count - maximumLoggedSaveFailures) more failures")
        }
        return lines
    }

    static let maximumLoggedSaveFailures = 5
}
