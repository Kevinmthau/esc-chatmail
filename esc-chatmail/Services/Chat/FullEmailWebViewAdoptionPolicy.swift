import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

enum FullEmailWebViewAdoptionPolicy {
    // Legacy opt-in flags. Adoption is now on by default, so these are retained only as no-ops for
    // backward compatibility; nothing reads them.
    static let enableLaunchArgument = "-ESCEnableFullEmailWebViewAdoption"
    static let enableEnvironmentKey = "ESC_ENABLE_FULL_EMAIL_WEBVIEW_ADOPTION"
    static let disableLaunchArgument = "-ESCDisableFullEmailWebViewAdoption"
    static let disableEnvironmentKey = "ESC_DISABLE_FULL_EMAIL_WEBVIEW_ADOPTION"

    // Backward-compatible aliases for the now-no-op enable flags.
    static let launchArgument = enableLaunchArgument
    static let environmentKey = enableEnvironmentKey

    static var allowsPrerenderedWebViewAdoption: Bool {
        isEnabled(
            arguments: ProcessInfo.processInfo.arguments,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static var explicitlyDisablesPrerenderedWebViewAdoption: Bool {
        isExplicitlyDisabled(
            arguments: ProcessInfo.processInfo.arguments,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static func isEnabled(arguments: [String], environment: [String: String]) -> Bool {
        // Adoption is on by default; only the explicit kill switch
        // (`-ESCDisableFullEmailWebViewAdoption` / `ESC_DISABLE_FULL_EMAIL_WEBVIEW_ADOPTION=1`)
        // disables it. The legacy enable flags (`enableLaunchArgument` / `enableEnvironmentKey`) are
        // retained as no-ops for backward compatibility.
        !isExplicitlyDisabled(arguments: arguments, environment: environment)
    }

    static func isExplicitlyDisabled(arguments: [String], environment: [String: String]) -> Bool {
        arguments.contains(disableLaunchArgument) || isEnabledEnvironmentValue(environment[disableEnvironmentKey])
    }

    private static func isEnabledEnvironmentValue(_ value: String?) -> Bool {
        guard let value else {
            return false
        }
        return value == "1"
    }
}
