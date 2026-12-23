import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

enum FullEmailWebViewAdoptionPolicy {
    static let disableLaunchArgument = "-ESCDisableFullEmailWebViewAdoption"
    static let disableEnvironmentKey = "ESC_DISABLE_FULL_EMAIL_WEBVIEW_ADOPTION"

    static var allowsPrerenderedWebViewAdoption: Bool {
        isEnabled(
            arguments: ProcessInfo.processInfo.arguments,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static func isEnabled(arguments: [String], environment: [String: String]) -> Bool {
        // Adoption is on by default; only the explicit kill switch
        // (`-ESCDisableFullEmailWebViewAdoption` / `ESC_DISABLE_FULL_EMAIL_WEBVIEW_ADOPTION=1`)
        // disables it.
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
