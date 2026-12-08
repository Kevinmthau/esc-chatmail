import Foundation

/// Turns a `MessageDebugSnapshot` into the debug package's files and its ZIP.
///
/// The files (`Entry.name`), each present only where its content exists:
/// - `README.txt`: what each file is and how the stages relate, for the person or agent reading it.
/// - `original.eml`: the raw message, the bytes Gmail returned for `format=raw`, unchanged.
///   Full report only.
/// - `original.html`, `plaintext.txt`: the first HTML and plain-text body parts of that message,
///   transfer- and charset-decoded, nothing else done to them.
/// - `stored.html`: the body sync stored and every display path starts from.
/// - `rendered.html`: the document the full-email reader hands its web view.
/// - `headers.json`, `mime-structure.json`: the message's headers and MIME tree.
/// - `diagnostics.json`: where the stages differ, what the parser had to tolerate, the row's
///   own facts and what failed while gathering.
/// - `environment.json`: app, OS, device and rendering configuration.
/// - `screenshot.png`: the message as drawn. Full report only.
///
/// The redacted report (`redacted: true`) passes every text through one `MessageDebugRedactor`
/// and leaves out `original.eml` and `screenshot.png`, which cannot be redacted.
enum MessageDebugPackageBuilder {
    static let formatVersion = 1

    static func entries(for snapshot: MessageDebugSnapshot, redacted: Bool) -> [DebugZipArchive.Entry] {
        let redactor = redacted ? MessageDebugRedactor() : nil
        let message = snapshot.raw.map { RawMIMEMessage(data: $0.data) }
        var entries: [DebugZipArchive.Entry] = []

        func add(_ name: String, _ text: String?) {
            guard let text else { return }
            entries.append(DebugZipArchive.Entry(name: name, data: Data(text.utf8)))
        }
        func html(_ text: String?) -> String? {
            guard let text else { return nil }
            return redactor?.redactHTML(text) ?? text
        }

        let originalHTML = message.flatMap { message in message.htmlBodyPart.map { message.decodedText(of: $0) } }
        let originalPlain = message.flatMap { message in message.plainTextBodyPart.map { message.decodedText(of: $0) } }

        add("README.txt", readme(redacted: redacted))
        if let raw = snapshot.raw, !redacted {
            entries.append(DebugZipArchive.Entry(name: "original.eml", data: raw.data))
        }
        add("original.html", html(originalHTML))
        add("plaintext.txt", (originalPlain ?? snapshot.storedPlainText).map { redactor?.maskText($0) ?? $0 })
        add("stored.html", html(snapshot.storedHTML))
        add("rendered.html", html(snapshot.renderedHTML))
        add("headers.json", json(headersObject(message, redactor: redactor)))
        add("mime-structure.json", json(mimeStructureObject(message, originalHTML: originalHTML, redactor: redactor)))
        add("diagnostics.json", json(diagnosticsObject(
            snapshot,
            message: message,
            originalHTML: originalHTML,
            originalPlain: originalPlain,
            redactor: redactor
        )))
        add("environment.json", json(snapshot.environment))
        if let png = snapshot.screenshotPNG, !redacted {
            entries.append(DebugZipArchive.Entry(name: "screenshot.png", data: png))
        }
        return entries
    }

    static func archive(for snapshot: MessageDebugSnapshot, redacted: Bool) throws -> Data {
        try DebugZipArchive.make(entries(for: snapshot, redacted: redacted), modifiedAt: snapshot.capturedAt)
    }

    /// `MushMail Debug <message> <date>[ redacted].zip`, the message ID hashed so the name says
    /// nothing about the mailbox.
    static func archiveFilename(for snapshot: MessageDebugSnapshot, redacted: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let id = String(MessageDebugHashing.sha256Hex(Data(snapshot.gmailMessageID.utf8)).prefix(8))
        return "MushMail Debug \(id) \(formatter.string(from: snapshot.capturedAt))\(redacted ? " redacted" : "").zip"
    }

    // MARK: - headers.json

    static func headersObject(_ message: RawMIMEMessage?, redactor: MessageDebugRedactor?) -> Any {
        guard let message else {
            return ["available": false, "reason": "The original message could not be retrieved."]
        }
        return [
            "available": true,
            "headers": message.root.headers.map { headerObject($0, redactor: redactor) }
        ]
    }

    private static func headerObject(_ header: RawMIMEHeader, redactor: MessageDebugRedactor?) -> [String: Any] {
        if let redactor {
            return ["name": header.name, "value": redactor.redactHeaderValue(name: header.name, value: header.value)]
        }
        var object: [String: Any] = ["name": header.name, "value": header.value]
        let decoded = header.decodedValue
        if decoded != header.value { object["decodedValue"] = decoded }
        return object
    }

    // MARK: - mime-structure.json

    static func mimeStructureObject(
        _ message: RawMIMEMessage?,
        originalHTML: String?,
        redactor: MessageDebugRedactor?
    ) -> Any {
        guard let message else {
            return ["available": false, "reason": "The original message could not be retrieved."]
        }
        let referenced = originalHTML.map {
            HTMLDebugMetrics.contentIDReferences(in: Array($0.lowercased().utf8))
        } ?? []
        var object: [String: Any] = [
            "available": true,
            "totalBytes": message.data.count,
            "warnings": message.allWarnings,
            "root": partObject(message.root, in: message, referencedContentIDs: referenced, redactor: redactor)
        ]
        object["htmlBodyPart"] = message.htmlBodyPart.map { $0.path.isEmpty ? "(message)" : $0.path }
        object["plainTextBodyPart"] = message.plainTextBodyPart.map { $0.path.isEmpty ? "(message)" : $0.path }
        return object
    }

    private static func partObject(
        _ part: RawMIMEPart,
        in message: RawMIMEMessage,
        referencedContentIDs: Set<String>,
        redactor: MessageDebugRedactor?
    ) -> [String: Any] {
        var object: [String: Any] = [
            "path": part.path.isEmpty ? "(message)" : part.path,
            "contentType": part.contentType,
            "contentTypeDeclared": part.hasExplicitContentType,
            "headerBytes": [part.headerRange.lowerBound, part.headerRange.upperBound],
            "bodyBytes": [part.bodyRange.lowerBound, part.bodyRange.upperBound],
            "encodedSize": part.bodyRange.count,
            "isAttachment": part.isAttachment,
            "headers": part.path.isEmpty
                ? [[String: Any]]()
                : part.headers.map { headerObject($0, redactor: redactor) }
        ]
        object["charset"] = part.charset
        object["transferEncoding"] = part.transferEncoding
        object["disposition"] = part.disposition
        if let boundary = part.boundary { object["boundary"] = redactor?.redactContentID(boundary) ?? boundary }
        if let filename = part.filename {
            object["filename"] = redactor?.redactFilename(filename) ?? filename
        }
        if let contentID = part.contentID {
            object["contentID"] = redactor?.redactContentID(contentID) ?? contentID
            object["referencedByHTML"] = referencedContentIDs.contains(contentID.lowercased())
        }
        if part.children.isEmpty {
            object["decodedSize"] = message.decodedBodyBytes(of: part).count
            if part.transferEncoding == "quoted-printable" {
                // Whether the app's QP rule would call these bytes already decoded and keep
                // them as they are (`TransferEncodingDecoder.isProvablyDecoded`). Sync reads
                // Gmail's `format=full` parts, not these bytes, so this is a hint, not a verdict.
                object["appQuotedPrintableRuleKeepsUndecoded"] =
                    TransferEncodingDecoder.isProvablyDecoded([UInt8](message.rawBodyBytes(of: part)))
            }
        }
        if !part.warnings.isEmpty { object["warnings"] = part.warnings }
        if !part.children.isEmpty {
            object["children"] = part.children.map {
                partObject($0, in: message, referencedContentIDs: referencedContentIDs, redactor: redactor)
            }
        }
        return object
    }

    // MARK: - diagnostics.json

    static func diagnosticsObject(
        _ snapshot: MessageDebugSnapshot,
        message: RawMIMEMessage?,
        originalHTML: String?,
        originalPlain: String?,
        redactor: MessageDebugRedactor?
    ) -> [String: Any] {
        var findings: [String] = []
        var object: [String: Any] = [
            "formatVersion": formatVersion,
            "mode": redactor == nil ? "full" : "redacted",
            "capturedAt": ISO8601DateFormatter().string(from: snapshot.capturedAt),
            "pipeline": pipelineDescription
        ]

        // Raw fetch.
        if let raw = snapshot.raw {
            var rawObject: [String: Any] = [
                "status": "retrieved",
                "bytes": raw.data.count,
                "sha256": MessageDebugHashing.sha256Hex(raw.data),
                "labels": raw.labelIDs.filter { $0 == $0.uppercased() }
            ]
            rawObject["gmailSizeEstimate"] = raw.sizeEstimate
            object["rawMessage"] = rawObject
        } else {
            object["rawMessage"] = ["status": "unavailable", "error": snapshot.rawFetchError ?? "unknown"]
            findings.append("The original message could not be retrieved; original.* files are missing.")
        }

        // Body selection in the original.
        if let message {
            var selection: [String: Any] = [:]
            if let part = message.htmlBodyPart { selection["html"] = bodyPartObject(part, in: message) }
            if let part = message.plainTextBodyPart { selection["plainText"] = bodyPartObject(part, in: message) }
            object["originalBodyParts"] = selection
            if message.htmlBodyPart == nil { findings.append("The original message has no text/html body part.") }
            if !message.allWarnings.isEmpty {
                findings.append("The MIME parser tolerated \(message.allWarnings.count) irregularities (mime-structure.json warnings).")
            }
        }

        // Stage comparisons. Worked out on the real text, never the masked one: masking maps
        // every letter to x and every URL to one placeholder, so a redacted comparison would
        // call stages equal that differ. Only the excerpts the report shows are redacted.
        func comparison(_ left: String, _ right: String) -> (TextDivergence, [String: Any]) {
            let divergence = TextDivergence(left, right)
            var shown = divergence.jsonObject
            if let redactor {
                shown["leftExcerpt"] = divergence.leftExcerpt.map { redactor.redactHTML($0) }
                shown["rightExcerpt"] = divergence.rightExcerpt.map { redactor.redactHTML($0) }
            }
            return (divergence, shown)
        }

        var stages: [String: Any] = [:]
        func stageMetrics(_ html: String) -> [String: Any] {
            let metrics = HTMLDebugMetrics(html)
            var shown = metrics.jsonObject
            if let redactor {
                shown["cidReferences"] = metrics.contentIDReferences.map { redactor.redactContentID($0) }.sorted()
            }
            return shown
        }
        if let originalHTML { stages["original"] = stageMetrics(originalHTML) }
        if let storedHTML = snapshot.storedHTML { stages["stored"] = stageMetrics(storedHTML) }
        if let renderedHTML = snapshot.renderedHTML { stages["rendered"] = stageMetrics(renderedHTML) }
        object["htmlStages"] = stages

        var comparisons: [String: Any] = [:]
        if let originalHTML, let storedHTML = snapshot.storedHTML {
            // The stored body is read trimmed (`CanonicalEmailContentLoader.canonicalHTMLSource`),
            // so the original is compared trimmed too: a part ending in CRLF is no difference.
            let (divergence, shown) = comparison(
                originalHTML.trimmingCharacters(in: .whitespacesAndNewlines),
                storedHTML.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            comparisons["originalVsStored"] = shown
            if !divergence.equalAfterLineEndingNormalization {
                if message?.hasBodyContinuation(ofType: "text/html") == true {
                    findings.append("The stored body differs from the original HTML part at line \(divergence.firstDifferenceLine ?? 0). The original has HTML after an inline file, which sync joins to the body (MIMEBodyExtractor); original.html holds the first part alone, so a difference where it ends is expected.")
                } else {
                    findings.append("The stored body differs from the original HTML part at line \(divergence.firstDifferenceLine ?? 0) (sync extraction or decoding).")
                }
            }
        }
        if let storedHTML = snapshot.storedHTML, let renderedHTML = snapshot.renderedHTML {
            comparisons["storedVsRendered"] = comparison(storedHTML, renderedHTML).1
        }
        object["comparisons"] = comparisons

        // Inline images.
        if let message, let originalHTML {
            let referenced = HTMLDebugMetrics.contentIDReferences(in: Array(originalHTML.lowercased().utf8))
            let available = message.contentIDs
            // Matched on the real values; only what the report shows is redacted.
            func shownContentIDs(_ ids: Set<String>) -> [String] {
                guard let redactor else { return ids.sorted() }
                return ids.map { redactor.redactContentID($0) }.sorted()
            }
            let missing = referenced.subtracting(available).sorted()
            object["inlineImages"] = [
                "referencedContentIDs": shownContentIDs(referenced),
                "contentIDsInMessage": shownContentIDs(available),
                "referencedButMissing": shownContentIDs(Set(missing))
            ]
            if !missing.isEmpty {
                findings.append("\(missing.count) cid: reference(s) in the HTML name no part of the message.")
            }
        }

        // Rendering.
        var rendering: [String: Any] = [:]
        rendering["presentation"] = snapshot.renderedPresentation
        rendering["sourceKind"] = snapshot.renderedSourceKind
        rendering["sourceLocation"] = snapshot.renderedSourceLocation
        rendering["storedSourceKind"] = snapshot.storedSourceKind
        rendering["storedSourceLocation"] = snapshot.storedSourceLocation
        if let base = snapshot.renderedBaseURL {
            rendering["baseURL"] = redactor?.redactURL(base) ?? base
        }
        object["rendering"] = rendering
        let renderedStageSkipped = snapshot.gatheringErrors.contains { $0.hasPrefix("rendered document: not loaded") }
        if renderedStageSkipped {
            findings.append("The rendered stage was not gathered: no HTML body file is on the device, and the reader would have fetched or written one.")
        } else if snapshot.renderedHTML == nil, snapshot.storedHTML != nil {
            // The rendered stage is read through the reader's local-only preparation, which
            // answers nothing where it refuses the HTML; the reader would then try a recovery
            // and otherwise show the plain text.
            findings.append("The reader's first preparation of the stored HTML gave nothing (the meaningful-content or quality checks, or a closed cache): \(MessageDebugInspector.readerFallbackNote).")
        } else if snapshot.renderedHTML == nil {
            findings.append("The reader produced no document for this message.")
        }
        if snapshot.storedHTML == nil, originalHTML != nil {
            findings.append("No HTML body is stored on the device for this message.")
        }

        // Row facts.
        if let store = snapshot.store {
            if store.bodyEvicted { findings.append("The body was evicted from the device (Message.bodyEvicted).") }
            object["store"] = storeObject(store, redactor: redactor)
        }

        object["gatheringErrors"] = snapshot.gatheringErrors
        object["findings"] = findings
        return object
    }

    private static func bodyPartObject(_ part: RawMIMEPart, in message: RawMIMEMessage) -> [String: Any] {
        let decoded = message.decodedBodyBytes(of: part)
        var object: [String: Any] = [
            "path": part.path.isEmpty ? "(message)" : part.path,
            "encodedBytes": part.bodyRange.count,
            "decodedBytes": decoded.count,
            "charsetReading": charsetReading(decoded, label: part.charset)
        ]
        object["charset"] = part.charset
        object["transferEncoding"] = part.transferEncoding
        return object
    }

    /// How `BodyCharsetDecoder` reads these bytes, in its own order.
    static func charsetReading(_ bytes: Data, label: String?) -> String {
        let lowered = label?.lowercased()
        if let lowered, lowered.hasPrefix("iso-2022"),
           bytes.allSatisfy({ $0 < 0x80 }), bytes.contains(0x1B),
           WHATWGCharset.decode(bytes, label: lowered) != nil {
            return "declared charset (ISO-2022 escapes)"
        }
        if String(data: bytes, encoding: .utf8) != nil {
            if let lowered, !WHATWGCharset.isUTF8(lowered), bytes.contains(where: { $0 >= 0x80 }) {
                return "UTF-8: bytes are valid UTF-8, so the declared \(lowered) is not used"
            }
            return "UTF-8"
        }
        if let lowered, WHATWGCharset.decode(bytes, label: lowered) != nil {
            return "declared charset"
        }
        return "UTF-8 with replacement characters (the bytes are valid in no known reading)"
    }

    private static func storeObject(_ store: MessageDebugStoreFacts, redactor: MessageDebugRedactor?) -> [String: Any] {
        [
            "internalDate": ISO8601DateFormatter().string(from: store.internalDate),
            "isFromMe": store.isFromMe,
            "isNewsletter": store.isNewsletter,
            "hasAttachments": store.hasAttachments,
            "bodyEvicted": store.bodyEvicted,
            "hasBodyStorageURI": store.hasBodyStorageURI,
            "richContentVerdict": Int(store.richContentVerdict),
            "richContentVerdictEpoch": Int(CacheVersioning.richContentVerdictEpoch),
            "systemLabels": store.systemLabels,
            "attachments": store.attachments.map { attachment -> [String: Any] in
                var object: [String: Any] = [
                    "filename": redactor?.redactFilename(attachment.filename) ?? attachment.filename,
                    "mimeType": attachment.mimeType,
                    "state": attachment.state,
                    "byteSize": attachment.byteSize,
                    "hasLocalFile": attachment.hasLocalFile,
                    "originalEvicted": attachment.originalEvicted
                ]
                object["contentID"] = attachment.contentID.map { redactor?.redactContentID($0) ?? $0 }
                object["gmailPartID"] = attachment.gmailPartID
                return object
            }
        ]
    }

    static let pipelineDescription: [String] = [
        "1 original: Gmail users.messages.get format=raw (original.eml), body parts decoded here (original.html, plaintext.txt)",
        "2 sync: Gmail format=full parts read by MIMEBodyExtractor/MessageProcessor; body written to the message file (stored.html)",
        "3 display: HTMLContentLoader.prepareOriginalHTMLForCaching sanitizes and wraps the stored body (rendered.html)",
        "4 render: FullEmailReaderWebView loads rendered.html with WKWebView.loadHTMLString at rendering.baseURL"
    ]

    // MARK: - README.txt

    static func readme(redacted: Bool) -> String {
        """
        MushMail message debug package (format \(formatVersion))\(redacted ? " — REDACTED" : "")

        Purpose: find where MushMail's display of this email diverges from the email itself.
        Compare the stages in order; diagnostics.json names the first difference between them.

        original.eml          The raw RFC 822 message exactly as Gmail delivered it (format=raw). \(redacted ? "Left out of a redacted report." : "Byte-for-byte; usable as a test fixture.")
        original.html         The message's first text/html part, transfer- and charset-decoded, unmodified.
        plaintext.txt         The message's first text/plain part (or the stored plain text).
        stored.html           The HTML body sync stored on the device, where every display path starts.
        rendered.html         The final document the full-email reader passes to WKWebView.
        headers.json          The message's top-level headers.
        mime-structure.json   The MIME tree: content types, charsets, transfer encodings, Content-IDs, byte ranges.
        diagnostics.json      Stage metrics and comparisons, cid: resolution, charset readings, findings, errors.
        environment.json      App version and build, OS, device, rendering configuration.
        screenshot.png        The message as MushMail drew it. \(redacted ? "Left out of a redacted report." : "")

        Pipeline:
        \(pipelineDescription.joined(separator: "\n"))

        \(redacted ? "Redaction: text is masked (letters to x, digits to 0), URLs keep only their scheme and extension, addresses become redacted-N@example.invalid, and non-structural header values are removed. Structure and CSS are kept; Content-IDs are kept unless shaped like an address, when they become the same placeholder wherever they appear." : "This report holds the full content of the email. Share it only with someone you trust with that email.")
        No OAuth token, API key or credential is included.
        """
    }

    // MARK: - JSON

    static func json(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
