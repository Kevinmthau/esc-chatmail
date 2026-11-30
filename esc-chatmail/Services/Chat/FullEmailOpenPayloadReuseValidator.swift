import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

private struct OriginalEmailWarmWrapperInputs: Equatable {
    let bodyTextFingerprint: String
    let senderEmail: String?
    let subject: String?

    init(request: OriginalEmailWarmRequest) {
        self.bodyTextFingerprint = Self.canonicalBodyTextFingerprint(for: request.bodyText)
        self.senderEmail = Self.normalized(request.senderEmail)
        self.subject = Self.normalized(request.subject)
    }

    private static func canonicalBodyTextFingerprint(for text: String?) -> String {
        guard let normalizedText = CanonicalEmailContentLoader.normalizedMeaningfulPlainText(from: text) else {
            return "nil"
        }

        return fingerprint(for: normalizedText)
    }

    private static func fingerprint(for text: String) -> String {
        StableFingerprint.sha256Prefix(text)
    }

    private static func normalized(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }
}

/// Whether a prepared payload may be handed to the reader. There is no key check: the stored key is
/// made from the payload's own source signature and HTML, so a key recomputed from the payload
/// always matched it, and computing it hashed the whole HTML on the main actor at every open
/// (architecture review 2026-11, `web-content-rendering#4`).
enum FullEmailOpenPayloadReuseValidator {
    static func decision(
        entryRequest: OriginalEmailWarmRequest,
        currentRequest: OriginalEmailWarmRequest,
        payload: FullEmailOpenPayload,
        currentSourceSignature: String?
    ) -> FullEmailOpenPayloadReuseDecision {
        if let currentSourceSignature {
            if currentSourceSignature != payload.sourceSignature {
                return .staleSource(currentSourceSignature: currentSourceSignature)
            }
        } else if payload.presentation == .html {
            return .missingCurrentHTMLSource
        }

        // The same raw request has the same wrapper inputs; only a request that differs is
        // normalized (its body text trimmed, folded and hashed) to see whether the difference
        // matters.
        guard entryRequest != currentRequest else {
            return .reusable
        }
        let entryWrapperInputs = OriginalEmailWarmWrapperInputs(request: entryRequest)
        let currentWrapperInputs = OriginalEmailWarmWrapperInputs(request: currentRequest)
        guard entryWrapperInputs == currentWrapperInputs else {
            return .wrapperInputsMismatch
        }

        return .reusable
    }
}
