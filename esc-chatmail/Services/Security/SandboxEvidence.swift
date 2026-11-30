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
        /// Signed with the entitlement set to the boolean true.
        case present
        /// The read answered, and the entitlement is missing or anything but the boolean true
        /// (an integer 1 or a string "YES" included).
        case absent
        /// The read failed or is not possible here (iOS, or no task): the environment decides.
        case unreadable
    }

    var entitlement: Entitlement
    var environment: [String: String]

    /// The entitlement this process was signed with, and its environment.
    static var current: SandboxEvidence {
        let evidence = SandboxEvidence(
            entitlement: processEntitlement,
            environment: ProcessInfo.processInfo.environment
        )
        logDisagreementOnce(evidence)
        return evidence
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

    /// What a read of the entitlement answered, as the tripwire counts it. Present only for a
    /// `CFBoolean` true, never for anything bridging to `true` in Swift: macOS sandboxes a process
    /// only on a real boolean (`_libsecinit_appsandbox_check` asks `xpc_dictionary_get_bool`,
    /// which answers false for an integer 1; measured in review), so a build signed with
    /// `<integer>1</integer>` runs unsandboxed, and `(value as? Bool) == true` read it as present.
    /// `Scripts/verify-mac-test-host.sh` asks the same (`is True`). An answer that is no boolean
    /// true is absent; only a failed read is unreadable, which lets the variable decide.
    static func entitlement(value: CFTypeRef?, readFailed: Bool) -> Entitlement {
        guard !readFailed else { return .unreadable }
        guard let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return .absent }
        // The type was checked on the line above.
        // swiftlint:disable:next force_cast
        return CFBooleanGetValue((value as! CFBoolean)) ? .present : .absent
    }

    private static func currentEntitlement() -> Entitlement {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else {
            return .unreadable
        }
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(task, appSandboxEntitlement as CFString, &error)
        if let error {
            error.release()
            return entitlement(value: nil, readFailed: true)
        }
        return entitlement(value: value, readFailed: false)
        #else
        return .unreadable
        #endif
    }

    /// Where the entitlement was read and the container's variable says otherwise, which no
    /// sandboxed or unsandboxed build is known to show: present without the variable (the
    /// trigger of mac-platform#6, a macOS that drops the variable) or absent with it (a variable
    /// set by hand in an unsigned build). Nil where they agree or the entitlement is unreadable.
    static func disagreement(_ evidence: SandboxEvidence) -> String? {
        let hasVariable = SandboxTripwirePolicy.destructiveCleanupVerdict(environment: evidence.environment) == .permitted
        switch (evidence.entitlement, hasVariable) {
        case (.present, false):
            return "the signed App Sandbox entitlement is present but \(SandboxTripwirePolicy.containerIdentifierEnvironmentKey) is not set; the entitlement decides (cleanups permitted)"
        case (.absent, true):
            return "\(SandboxTripwirePolicy.containerIdentifierEnvironmentKey) is set but the signed App Sandbox entitlement is absent; the entitlement decides (cleanups refused)"
        default:
            return nil
        }
    }

    private static let disagreementLock = NSLock()
    nonisolated(unsafe) private static var hasLoggedDisagreement = false

    /// One warning a process, on the first evidence that disagrees, with no paths.
    private static func logDisagreementOnce(_ evidence: SandboxEvidence) {
        guard let disagreement = disagreement(evidence) else { return }
        let isFirst = disagreementLock.withLock { () -> Bool in
            guard !hasLoggedDisagreement else { return false }
            hasLoggedDisagreement = true
            return true
        }
        guard isFirst else { return }
        Log.warning("Sandbox evidence disagrees: \(unredacted: disagreement).", category: .general)
    }
}
