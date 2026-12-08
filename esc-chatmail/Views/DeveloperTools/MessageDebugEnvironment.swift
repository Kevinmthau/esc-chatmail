#if os(iOS)
import SwiftUI
import UIKit

/// `environment.json`: the app, the OS, the device and the settings that change how a message
/// is drawn. No account, address, token or identifier of the device or the user.
@MainActor
enum MessageDebugEnvironment {
    static func current(colorScheme: ColorScheme, bundle: Bundle = .main) -> [String: String] {
        let device = UIDevice.current
        let screen = UIScreen.main
        return [
            "appVersion": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "os": "\(device.systemName) \(device.systemVersion)",
            "deviceModel": hardwareModelIdentifier(),
            "deviceFamily": device.model,
            "screenPoints": "\(Int(screen.bounds.width))x\(Int(screen.bounds.height))",
            "screenScale": "\(screen.scale)",
            "colorScheme": colorScheme == .dark ? "dark" : "light",
            "contentSizeCategory": UIApplication.shared.preferredContentSizeCategory.rawValue,
            "increaseContrast": "\(UIAccessibility.isDarkerSystemColorsEnabled)",
            "reduceMotion": "\(UIAccessibility.isReduceMotionEnabled)",
            "preferredLanguage": Locale.preferredLanguages.first ?? "unknown",
            "readerPreparedForDarkMode": "false",
            "renderingEngine": "WKWebView (loadHTMLString)",
            "richContentVerdictEpoch": "\(CacheVersioning.richContentVerdictEpoch)",
            "previewSnapshotRendererVersion": CacheVersioning.previewSnapshotRendererVersion,
            "chatPreviewDerivationVersion": CacheVersioning.chatPreviewDerivationVersion,
            "debugPackageFormat": "\(MessageDebugPackageBuilder.formatVersion)"
        ]
    }

    /// `iPhone17,1` and the like (`utsname.machine`); the simulator's own model where it says.
    static func hardwareModelIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return "\(simulated) (Simulator)"
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        return machine.isEmpty ? "unknown" : machine
    }
}
#endif
