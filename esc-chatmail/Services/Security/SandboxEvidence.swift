import Foundation
#if os(macOS)
import Security
#endif

/// What this process can tell about its App Sandbox, for `SandboxTripwirePolicy`
/// (architecture review 2026-11, mac-platform#6).
///
/// The signed entitlement, read from the running task, is the proof; the container's
/// environment variable counts only where that read failed. The variable alone was the proof
/// before, and a sandboxed process that lacked it (no macOS release is known to) would have
/// refused every cleanup: a sign-out would keep its reset marker, and no later sign-in could
/// publish a session. Read the other way, a variable set by a scheme in an unsigned process
/// cannot open the tripwire while the entitlement reads absent.
struct SandboxEvidence: Equatable, Sendable {
    /// The `com.apple.security.app-sandbox` entitlement as the running task reports it.
    enum Entitlement: Equatable, Sendable {
        /// Signed with the entitlement set to true.
        case present
        /// The read answered, and the entitlement is missing or not true.
        case absent
        /// The read failed or is not possible here (iOS, or no task): the environment decides.
        case unreadable
    }

    var entitlement: Entitlement
    var environment: [String: String]

    /// The entitlement this process was signed with, and its environment.
    static var current: SandboxEvidence {
        SandboxEvidence(
            entitlement: processEntitlement,
            environment: ProcessInfo.processInfo.environment
        )
    }

    /// Read once: a process's signature does not change while it runs.
    static let processEntitlement = currentEntitlement()

    /// An environment alone, as the tripwire read it before the entitlement counted: what an
    /// unreadable entitlement falls back to. Tests that inject an environment use it, so a
    /// refusal they pin holds in a sandboxed Mac test host too.
    static func environmentOnly(_ environment: [String: String]) -> SandboxEvidence {
        SandboxEvidence(entitlement: .unreadable, environment: environment)
    }

    static let appSandboxEntitlement = "com.apple.security.app-sandbox"

    private static func currentEntitlement() -> Entitlement {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else {
            return .unreadable
        }
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(task, appSandboxEntitlement as CFString, &error)
        if let error {
            error.release()
            return .unreadable
        }
        return (value as? Bool) == true ? .present : .absent
        #else
        return .unreadable
        #endif
    }
}
