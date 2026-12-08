import Foundation

protocol CanonicalEmailContentLoading: Sendable {
    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool
    ) async -> CanonicalEmailContent?

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent?

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?
    ) async -> CanonicalEmailContent?

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent?

    func currentHTMLSourceSignature(
        messageId: String,
        bodyStorageURI: String?
    ) -> String?

    /// The message file's signature (`HTMLContentHandler.messageFileSignature`): a stat, not a read.
    func currentMessageFileSignature(messageId: String) -> String?

    /// The same, within a caller's account generation: nil once that generation is retired. The
    /// warm takes its token through this, under the generation it reads the body with.
    func currentMessageFileSignature(
        messageId: String,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> String?
}

extension CanonicalEmailContentLoading {
    func currentHTMLSourceSignature(
        messageId: String,
        bodyStorageURI: String?
    ) -> String? {
        nil
    }

    func currentMessageFileSignature(messageId: String) -> String? {
        nil
    }

    func currentMessageFileSignature(
        messageId: String,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> String? {
        nil
    }
}

final class CanonicalEmailContentLoader: CanonicalEmailContentLoading, @unchecked Sendable {
    static let shared = CanonicalEmailContentLoader()

    private let contentHandler: HTMLContentHandler
    private let recoveryService: any HTMLContentRecovering
    private let richContentVerdictRefresher: any RichContentVerdictRefreshing
    init(
        contentHandler: HTMLContentHandler = .shared,
        recoveryService: any HTMLContentRecovering = HTMLContentRecoveryService.shared,
        richContentVerdictRefresher: any RichContentVerdictRefreshing = RichContentVerdictRefresher.shared
    ) {
        self.contentHandler = contentHandler
        self.recoveryService = recoveryService
        self.richContentVerdictRefresher = richContentVerdictRefresher
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool = true
    ) async -> CanonicalEmailContent? {
        await loadCanonicalEmailContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            allowRecovery: allowRecovery,
            expectedAccountGeneration: nil
        )
    }

    func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        await loadCanonicalEmailContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            allowRecovery: allowRecovery,
            persistsRawSourceHTML: true,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    /// What is stored on the device for the message, read and nothing else: no recovery from
    /// Gmail, and HTML found in a raw-source `bodyText` is returned without being saved as the
    /// message file (no cache invalidation, verdict refresh or source-change post). Developer
    /// Tools reads the stored stage this way so that inspecting a message never changes it.
    func readStoredCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        await loadCanonicalEmailContent(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            allowRecovery: false,
            persistsRawSourceHTML: false,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    private func loadCanonicalEmailContent(
        messageId: String,
        bodyStorageURI: String?,
        bodyText: String?,
        allowRecovery: Bool,
        persistsRawSourceHTML: Bool,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        guard let accountGeneration = expectedAccountGeneration ?? contentHandler.captureAccountGeneration(),
              contentHandler.isAccountGenerationCurrent(accountGeneration) else {
            return nil
        }
        let normalizedPlainText = Self.normalizedMeaningfulPlainText(from: bodyText)

        if contentHandler.htmlFileExists(for: messageId, expectedGeneration: accountGeneration),
           let html = canonicalHTMLSource(from: contentHandler.loadHTML(
               for: messageId,
               expectedGeneration: accountGeneration
           )) {
            return logAndReturn(
                CanonicalEmailContent(
                    html: html,
                    plainText: normalizedPlainText,
                    sourceKind: .html,
                    sourceLocation: .messageFile
                ),
                messageId: messageId,
                accountGeneration: accountGeneration
            )
        }

        if let bodyStorageURI,
           let url = StorageURIResolver.resolve(bodyStorageURI),
           FileManager.default.fileExists(atPath: url.path),
           let html = canonicalHTMLSource(from: contentHandler.loadHTML(
               from: url,
               expectedGeneration: accountGeneration
           )) {
            return logAndReturn(
                CanonicalEmailContent(
                    html: html,
                    plainText: normalizedPlainText,
                    sourceKind: .html,
                    sourceLocation: .storageURI
                ),
                messageId: messageId,
                accountGeneration: accountGeneration
            )
        }

        let rawExtraction = bodyText.map(RawEmailSourceSanitizer.extractHTMLResult(from:)) ?? .notRawSource
        if rawExtraction != .notRawSource {
            let decodeStart = CFAbsoluteTimeGetCurrent()
            OriginalEmailTelemetry.log(
                event: "original_email_decode_started",
                messageId: messageId,
                source: "raw_cache",
                detail: "stage=raw_mime_extract"
            )

            if case .html(let rawSourceHTML) = rawExtraction,
               let html = canonicalHTMLSource(from: rawSourceHTML) {
                OriginalEmailTelemetry.log(
                    event: "original_email_decode_completed",
                    messageId: messageId,
                    source: "raw_cache",
                    duration: CFAbsoluteTimeGetCurrent() - decodeStart,
                    detail: "stage=raw_mime_extract"
                )

                let content = CanonicalEmailContent(
                    html: html,
                    plainText: normalizedPlainText,
                    sourceKind: .html,
                    sourceLocation: .rawSourceHTML
                )

                guard persistsRawSourceHTML else {
                    return logAndReturn(content, messageId: messageId, accountGeneration: accountGeneration)
                }

                // Capture every dependent cache epoch before the write. If an
                // account transition happens after this point, the save or
                // each subsequent invalidation rejects the stale generation
                // instead of evicting the newly reopened account's content.
                guard let invalidationContext = await HTMLContentLoader.shared
                    .captureInvalidationAccountContext(
                        expectedAccountGeneration: accountGeneration
                    ),
                    contentHandler.isAccountGenerationCurrent(accountGeneration) else {
                    return nil
                }

                let writeStart = CFAbsoluteTimeGetCurrent()
                if contentHandler.saveHTML(
                    html,
                    for: messageId,
                    expectedGeneration: accountGeneration
                ) != nil {
                    OriginalEmailTelemetry.log(
                        event: "original_email_db_write_completed",
                        messageId: messageId,
                        source: "raw_cache",
                        duration: CFAbsoluteTimeGetCurrent() - writeStart,
                        detail: "storage=html_file"
                    )
                    await HTMLContentLoader.shared.invalidateContent(
                        messageId: messageId,
                        accountContext: invalidationContext
                    )
                    guard contentHandler.isAccountGenerationCurrent(accountGeneration) else {
                        return nil
                    }
                    // The row now has an HTML file, which its stored rich-content
                    // verdict predates: the classifier's candidate is the same HTML
                    // as before (it was read out of the raw-source body), but the
                    // has-HTML-source term just became true. Reached from inside a
                    // rendered-cache producer that the invalidation above has just
                    // cancelled, so the refresh is scheduled detached, not awaited.
                    richContentVerdictRefresher.scheduleRefresh(
                        messageID: messageId,
                        handler: contentHandler
                    )
                    await MainActor.run {
                        HTMLContentLoader.postContentSourceDidChange(
                            messageId: messageId,
                            sourceSignature: content.sourceSignature
                        )
                    }
                } else {
                    OriginalEmailTelemetry.log(
                        event: "original_email_db_write_failed",
                        messageId: messageId,
                        source: "raw_cache",
                        duration: CFAbsoluteTimeGetCurrent() - writeStart,
                        detail: "storage=html_file failure_reason=save_html_failed"
                    )
                }

                return logAndReturn(
                    content,
                    messageId: messageId,
                    accountGeneration: accountGeneration
                )
            }

            OriginalEmailTelemetry.log(
                event: "original_email_decode_failed",
                messageId: messageId,
                source: "raw_cache",
                duration: CFAbsoluteTimeGetCurrent() - decodeStart,
                detail: "stage=raw_mime_extract failure_reason=no_html_part"
            )
        }

        if allowRecovery,
           let recoveredContent = await recoverCanonicalEmailContent(
            messageId: messageId,
            bodyText: bodyText,
            accountGeneration: accountGeneration
           ) {
            return recoveredContent
        }

        guard let normalizedPlainText else {
            Log.diagnostic(
                .htmlPreview,
                level: .info,
                "CanonicalEmailContentLoader message \(messageId): no canonical content",
                category: .ui
            )
            return nil
        }

        return logAndReturn(
            CanonicalEmailContent(
                html: nil,
                plainText: normalizedPlainText,
                sourceKind: .plainText,
                sourceLocation: .plainText
            ),
            messageId: messageId,
            accountGeneration: accountGeneration
        )
    }

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?
    ) async -> CanonicalEmailContent? {
        await recoverCanonicalEmailContent(
            messageId: messageId,
            bodyText: bodyText,
            expectedAccountGeneration: nil
        )
    }

    func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) async -> CanonicalEmailContent? {
        guard let accountGeneration = expectedAccountGeneration ?? contentHandler.captureAccountGeneration(),
              contentHandler.isAccountGenerationCurrent(accountGeneration) else {
            return nil
        }
        guard let recoveryGeneration = await recoveryService.captureAccountGeneration(),
              contentHandler.isAccountGenerationCurrent(accountGeneration) else {
            return nil
        }
        return await recoverCanonicalEmailContent(
            messageId: messageId,
            bodyText: bodyText,
            accountGeneration: accountGeneration,
            recoveryGeneration: recoveryGeneration
        )
    }

    private func recoverCanonicalEmailContent(
        messageId: String,
        bodyText: String?,
        accountGeneration: HTMLContentAccountGeneration,
        recoveryGeneration: HTMLContentRecoveryAccountGeneration? = nil
    ) async -> CanonicalEmailContent? {
        guard contentHandler.isAccountGenerationCurrent(accountGeneration) else {
            return nil
        }
        let resolvedRecoveryGeneration: HTMLContentRecoveryAccountGeneration
        if let recoveryGeneration {
            resolvedRecoveryGeneration = recoveryGeneration
        } else if let captured = await recoveryService.captureAccountGeneration() {
            resolvedRecoveryGeneration = captured
        } else {
            return nil
        }
        guard contentHandler.isAccountGenerationCurrent(accountGeneration),
              let recoveredHTML = await recoveryService.recoverHTMLContent(
                  messageId: messageId,
                  expectedAccountGeneration: resolvedRecoveryGeneration
              ) else {
            return nil
        }
        guard contentHandler.isAccountGenerationCurrent(accountGeneration) else {
            return nil
        }

        let decodeStart = CFAbsoluteTimeGetCurrent()
        OriginalEmailTelemetry.log(
            event: "original_email_decode_started",
            messageId: messageId,
            source: "provider_fetch",
            detail: "stage=recovered_html_canonicalize"
        )

        guard let html = canonicalHTMLSource(from: recoveredHTML) else {
            OriginalEmailTelemetry.log(
                event: "original_email_decode_failed",
                messageId: messageId,
                source: "provider_fetch",
                duration: CFAbsoluteTimeGetCurrent() - decodeStart,
                detail: "stage=recovered_html_canonicalize failure_reason=invalid_html"
            )
            return nil
        }

        OriginalEmailTelemetry.log(
            event: "original_email_decode_completed",
            messageId: messageId,
            source: "provider_fetch",
            duration: CFAbsoluteTimeGetCurrent() - decodeStart,
            detail: "stage=recovered_html_canonicalize"
        )

        return logAndReturn(
            CanonicalEmailContent(
                html: html,
                plainText: Self.normalizedMeaningfulPlainText(from: bodyText),
                sourceKind: .recoveredHTML,
                sourceLocation: .recoveredHTML
            ),
            messageId: messageId,
            accountGeneration: accountGeneration
        )
    }

    func currentMessageFileSignature(messageId: String) -> String? {
        guard let accountGeneration = contentHandler.captureAccountGeneration() else {
            return nil
        }
        return contentHandler.messageFileSignature(for: messageId, expectedGeneration: accountGeneration)
    }

    func currentMessageFileSignature(
        messageId: String,
        expectedAccountGeneration: HTMLContentAccountGeneration?
    ) -> String? {
        guard let expectedAccountGeneration else {
            return nil
        }
        return contentHandler.messageFileSignature(for: messageId, expectedGeneration: expectedAccountGeneration)
    }

    func currentHTMLSourceSignature(
        messageId: String,
        bodyStorageURI: String?
    ) -> String? {
        guard let accountGeneration = contentHandler.captureAccountGeneration() else {
            return nil
        }
        return contentHandler.canonicalHTMLSourceSignature(
            messageId: messageId,
            bodyStorageURI: bodyStorageURI,
            expectedGeneration: accountGeneration
        )
    }

    private func logAndReturn(
        _ content: CanonicalEmailContent,
        messageId: String,
        accountGeneration: HTMLContentAccountGeneration
    ) -> CanonicalEmailContent? {
        guard contentHandler.isAccountGenerationCurrent(accountGeneration) else {
            return nil
        }
        Log.diagnostic(
            .htmlPreview,
            level: .info,
            "CanonicalEmailContentLoader message \(messageId): sourceKind=\(content.sourceKind.rawValue) sourceLocation=\(content.sourceLocation.rawValue) hasHTML=\(content.hasHTMLSource)",
            category: .ui
        )
        return content
    }

    private func canonicalHTMLSource(from html: String?) -> String? {
        guard let html else { return nil }

        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if PlainTextWrapperMarkers.containsMarker(trimmed) {
            return nil
        }

        return trimmed
    }

    /// A stored plain-text body made ready to show (`PlainTextBodyNormalizer`), or nil where
    /// nothing but whitespace is left.
    static func normalizedMeaningfulPlainText(from text: String?) -> String? {
        PlainTextBodyNormalizer.normalizedMeaningfulPlainText(from: text)
    }
}

/// Detects old generated plain-text wrappers without copying ordinary HTML to lowercase.
enum PlainTextWrapperMarkers {
    static func containsMarker(_ html: String, onLowercase: (() -> Void)? = nil) -> Bool {
        let prefix: [UInt8] = Array("esc-plain-".utf8)
        let candidate = html.utf8.withContiguousStorageIfAvailable { bytes in
            bytes.count >= prefix.count && (0...(bytes.count - prefix.count)).contains { start in
                prefix.indices.allSatisfy { offset in
                    let byte = bytes[start + offset]
                    return (byte >= 65 && byte <= 90 ? byte + 32 : byte) == prefix[offset]
                }
            }
        }
        guard candidate != false else { return false }
        onLowercase?()
        let lowercased = html.lowercased()
        return lowercased.contains("esc-plain-text-styles") ||
            lowercased.contains("esc-plain-main") || lowercased.contains("esc-plain-details")
    }
}
