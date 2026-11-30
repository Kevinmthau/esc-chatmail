#if os(macOS)
import AppKit

/// One MushMail process at a time in this container (architecture review 2026-11,
/// mac-platform#2).
///
/// A local Mac build and the installed MushMail share the bundle ID, so they share the
/// container: the store, its files and the preferences. Two processes on one store were
/// guarded by nothing. The second one's launch reconcile reads the first one's in-flight
/// send as abandoned and marks it Not sent; both run sync, cleanup and maintenance passes
/// whose account-work fences are each process's own; and a model a branch changed migrates
/// the store under the other process. Xcode's Run starts a second process beside a running
/// app whose bundle sits at another path, which LaunchServices does not fold into the first.
///
/// So `esc_chatmailApp.init` takes the lock second, right after `MacUnitTestHostGuard`,
/// before anything sets up a directory, removes a file or touches the store, and a process
/// that finds it held brings the holder forward and exits (an exit, not a trap: a second
/// launch is not a crash, and a trap would put up the crash dialog). It is a kernel lock
/// on a descriptor (`ProcessInstanceLock`), so a process that crashed or was killed leaves
/// none behind. A lock that cannot be taken for another reason (the file could not be
/// created) is logged and the process runs without it: a failure to lock must never keep
/// the app from opening.
///
/// The unit-test host takes no lock: it runs on a store of its own
/// (`CoreDataStack.makeUnitTestHostStoreURL()`), and a Mac test run must not exit because
/// the installed app is open. Nor does a process Xcode runs for its previews
/// (`XCODE_RUNNING_FOR_PREVIEWS`), whether or not one runs this `init` (not measured): a
/// preview agent holding the lock would make the app the user opens next exit at launch.
@MainActor
enum MacSingleInstanceGuard {
    enum Outcome {
        /// This process holds the lock, for as long as the value lives.
        case holdsTheLock(ProcessInstanceLock)
        /// Another process holds it.
        case anotherProcessHoldsIt
        /// No lock could be taken (`errno`); the process runs without one.
        case runsWithoutTheLock(errno: Int32)
    }

    /// Held for the life of the process: the kernel releases it when the process ends.
    private static var heldLock: ProcessInstanceLock?

    /// Beside the store, in the container's Application Support: the store is what two
    /// processes must not share. Nothing removes the file: a store reset and the fresh-install
    /// cleanup remove the store's own files by name, and a sign-out's tombstones are of the
    /// attachment folders.
    static var lockURL: URL {
        CoreDataStack.defaultStoreURL
            .deletingLastPathComponent()
            .appendingPathComponent("ESCChatmail.instance-lock")
    }

    /// The environment entry Xcode sets in a process it runs for its previews.
    static let previewsEnvironmentKey = "XCODE_RUNNING_FOR_PREVIEWS"

    /// Whether this process takes the lock: neither a unit-test host nor a previews process.
    static func takesTheLock(isRunningUnitTests: Bool, environment: [String: String]) -> Bool {
        !isRunningUnitTests && environment[previewsEnvironmentKey] != "1"
    }

    /// Takes the lock for this process, or exits after bringing forward the process that
    /// holds it. Outside the unit-test host and previews only (`takesTheLock`).
    static func takeLockOrExit(
        isRunningUnitTests: Bool = RuntimeEnvironment.isRunningUnitTests,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard takesTheLock(isRunningUnitTests: isRunningUnitTests, environment: environment),
              heldLock == nil else { return }
        switch takeLock(at: lockURL) {
        case .holdsTheLock(let lock):
            heldLock = lock
        case .anotherProcessHoldsIt:
            Log.warning(
                "Another MushMail process is using this mailbox; bringing it forward and exiting",
                category: .general
            )
            bringForwardTheProcessHoldingTheLock()
            exit(EXIT_SUCCESS)
        case .runsWithoutTheLock(let code):
            Log.error(
                "Could not take the single-instance lock (errno \(code)); running without it",
                category: .general
            )
        }
    }

    /// The lock at `url`, its directory made first. Apart from `takeLockOrExit` so a test
    /// reaches it with a file of its own: no test may take the container's lock, which the
    /// installed app holds while it runs.
    static func takeLock(at url: URL) -> Outcome {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            Log.error("Could not create the single-instance lock's directory", category: .general, error: error)
        }
        switch ProcessInstanceLock.acquire(at: url) {
        case .acquired(let lock):
            return .holdsTheLock(lock)
        case .heldElsewhere:
            return .anotherProcessHoldsIt
        case .unavailable(let code):
            return .runsWithoutTheLock(errno: code)
        }
    }

    /// Best effort and not measured: whether the system lets a process that is still
    /// launching activate another is its decision.
    private static func bringForwardTheProcessHoldingTheLock() {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return }
        let ownIdentifier = ProcessInfo.processInfo.processIdentifier
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first { $0.processIdentifier != ownIdentifier }?
            .activate()
    }
}
#endif
