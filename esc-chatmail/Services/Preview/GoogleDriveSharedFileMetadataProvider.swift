import Foundation

struct GoogleDriveSharedFileMetadata: Equatable, Sendable {
    let title: String
    let thumbnailURL: String?
}

actor GoogleDriveSharedFileMetadataProvider {
    static let shared = GoogleDriveSharedFileMetadataProvider()

    private let session: URLSession
    private var requestManager = InFlightRequestManager<String, FetchResult>(
        maxFailedKeys: 256
    )
    private enum FetchResult: Sendable {
        case success(GoogleDriveSharedFileMetadata)
        case failure(TimeInterval)
    }
    private var failures: [String: Date] = [:]
    private let now: @Sendable () -> Date
    private var cachedMetadata: [String: GoogleDriveSharedFileMetadata] = [:]

    init(session: URLSession = SSRFGuardingURLSession.shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.now = now
    }

    /// Hosts allowed to be fetched for shared-file metadata. Defense-in-depth:
    /// `SharedDocumentLinkExtractor.googleWorkspaceKind(for:)` already restricts
    /// what becomes a `SharedDocumentLink`, but anchoring the allowlist here
    /// keeps the fetcher safe if the extractor ever loosens.
    private static let allowedHosts: Set<String> = [
        "drive.google.com",
        "docs.google.com"
    ]

    func metadata(for link: SharedDocumentLink) async -> GoogleDriveSharedFileMetadata {
        let cacheKey = link.id

        if let cached = cachedMetadata[cacheKey] {
            return cached
        }

        guard link.supportsAttachmentPreviewCard else {
            return Self.fallbackMetadata(for: link)
        }

        let requestKey = link.url.absoluteString
        if let expiry = failures[requestKey], expiry > now() {
            return Self.fallbackMetadata(for: link)
        }
        failures[requestKey] = nil
        let session = self.session
        let manager = requestManager
        let fetchedMetadata = await manager.deduplicated(key: requestKey) {
            await Self.fetchMetadata(for: link, session: session)
        }

        // Clearing the account cache also retires requests that are still returning.
        guard manager === requestManager else { return Self.fallbackMetadata(for: link) }
        switch fetchedMetadata {
        case .success(let metadata):
            cachedMetadata[cacheKey] = metadata
            failures[requestKey] = nil
            return metadata
        case .failure(let interval):
            if failures.count >= 256, let key = failures.keys.first { failures[key] = nil }
            failures[requestKey] = now().addingTimeInterval(interval)
        case nil:
            break
        }
        return Self.fallbackMetadata(for: link)
    }

    func clearCache() {
        requestManager = InFlightRequestManager(maxFailedKeys: 256)
        cachedMetadata.removeAll()
        failures.removeAll()
    }

    static func fallbackMetadata(for link: SharedDocumentLink) -> GoogleDriveSharedFileMetadata {
        GoogleDriveSharedFileMetadata(
            title: link.kind.title,
            thumbnailURL: fallbackThumbnailURL(for: link)
        )
    }

    static func parseMetadata(
        from html: String,
        link: SharedDocumentLink
    ) -> GoogleDriveSharedFileMetadata? {
        let rawTitle =
            extractMetaContent(named: "og:title", from: html) ??
            extractMetaContent(named: "twitter:title", from: html) ??
            extractTitleTag(from: html)

        if isBlockedDocumentPageTitle(rawTitle) {
            return nil
        }

        let resolvedTitle = normalizedTitle(rawTitle, link: link) ?? link.kind.title

        let resolvedThumbnailURL =
            normalizedURLString(
                extractMetaContent(named: "og:image", from: html) ??
                extractMetaContent(named: "twitter:image", from: html)
            ) ??
            fallbackThumbnailURL(for: link)

        return GoogleDriveSharedFileMetadata(
            title: resolvedTitle,
            thumbnailURL: resolvedThumbnailURL
        )
    }

    private static func fetchMetadata(
        for link: SharedDocumentLink,
        session: URLSession
    ) async -> FetchResult? {
        guard link.supportsAttachmentPreviewCard else {
            return nil
        }

        guard let host = link.url.host?.lowercased(),
              allowedHosts.contains(host),
              !PrivateNetworkAddressDetector.isPrivateOrReserved(link.url) else {
            return nil
        }

        var request = URLRequest(url: link.url)
        request.timeoutInterval = 10
        request.cachePolicy = .returnCacheDataElseLoad
        request.setValue(
            "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        if #available(iOS 14.5, *) {
            request.assumesHTTP3Capable = false
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return .failure(30) }
            guard (200...299).contains(httpResponse.statusCode) else {
                return .failure((400...499).contains(httpResponse.statusCode) ? 600 : 30)
            }
            guard !data.isEmpty else { return .failure(30) }

            guard let html = decodedHTML(from: data) else { return .failure(30) }
            guard let metadata = parseMetadata(from: html, link: link) else { return .failure(600) }
            return .success(metadata)
        } catch {
            return .failure(30)
        }
    }

    private static func decodedHTML(from data: Data) -> String? {
        if let utf8String = String(data: data, encoding: .utf8), !utf8String.isEmpty {
            return utf8String
        }

        if let unicodeString = String(data: data, encoding: .unicode), !unicodeString.isEmpty {
            return unicodeString
        }

        if let asciiString = String(data: data, encoding: .ascii), !asciiString.isEmpty {
            return asciiString
        }

        let lossyString = String(decoding: data, as: UTF8.self)
        return lossyString.isEmpty ? nil : lossyString
    }

    private static func extractMetaContent(named name: String, from html: String) -> String? {
        let escapedName = NSRegularExpression.escapedPattern(for: name)
        let patterns = [
            "<meta\\b[^>]*(?:property|name)\\s*=\\s*[\"']\(escapedName)[\"'][^>]*content\\s*=\\s*([\"'])((?:(?!\\1)[\\s\\S])*?)\\1[^>]*>",
            "<meta\\b[^>]*content\\s*=\\s*([\"'])((?:(?!\\1)[\\s\\S])*?)\\1[^>]*(?:property|name)\\s*=\\s*([\"'])\(escapedName)\\3[^>]*>",
        ]

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive]
            ) else {
                continue
            }

            let range = NSRange(html.startIndex..., in: html)
            guard let match = regex.firstMatch(in: html, options: [], range: range),
                  let contentRange = Range(match.range(at: 2), in: html) else {
                continue
            }

            return String(html[contentRange])
        }

        return nil
    }

    private static func extractTitleTag(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: "<title\\b[^>]*>([\\s\\S]*?)</title>",
            options: [.caseInsensitive]
        ) else {
            return nil
        }

        let range = NSRange(html.startIndex..., in: html)
        guard let match = regex.firstMatch(in: html, options: [], range: range),
              let titleRange = Range(match.range(at: 1), in: html) else {
            return nil
        }

        return String(html[titleRange])
    }

    private static func normalizedTitle(_ rawTitle: String?, link: SharedDocumentLink) -> String? {
        guard let rawTitle = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTitle.isEmpty else {
            return nil
        }

        var title = HTMLEntityDecoder.decode(rawTitle)
        title = RegexSanitizer.replace(in: title, regex: RegexSanitizer.whitespaceRunRegex, with: " ")
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)

        let suffixPatterns = [
            "\\s[-–]\\sGoogle Docs$",
            "\\s[-–]\\sGoogle Sheets$",
            "\\s[-–]\\sGoogle Slides$",
            "\\s[-–]\\sGoogle Drive$",
        ]

        for pattern in suffixPatterns {
            title = title.replacingOccurrences(
                of: pattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
        }

        let genericTitles = Set([
            "google docs",
            "google sheets",
            "google slides",
            "google drive",
            "access denied - google docs",
            "sign in - google accounts",
            "google docs: sign-in",
            "google drive: sign-in",
        ])

        let lowercasedTitle = title.lowercased()
        guard !genericTitles.contains(lowercasedTitle) else {
            return nil
        }

        if lowercasedTitle.hasPrefix("sign in") || lowercasedTitle.hasPrefix("access denied") {
            return nil
        }

        return title.isEmpty ? link.kind.title : title
    }

    private static func isBlockedDocumentPageTitle(_ rawTitle: String?) -> Bool {
        guard let rawTitle = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTitle.isEmpty else {
            return false
        }

        var normalizedTitle = HTMLEntityDecoder.decode(rawTitle)
        normalizedTitle = RegexSanitizer.replace(in: normalizedTitle, regex: RegexSanitizer.whitespaceRunRegex, with: " ")
        normalizedTitle = normalizedTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        let lowercasedTitle = normalizedTitle.lowercased()
        let blockedTitles = Set([
            "access denied - google docs",
            "sign in - google accounts",
            "google docs: sign-in",
            "google drive: sign-in",
        ])

        if blockedTitles.contains(lowercasedTitle) {
            return true
        }

        return lowercasedTitle.hasPrefix("sign in") || lowercasedTitle.hasPrefix("access denied")
    }

    private static func normalizedURLString(_ rawURL: String?) -> String? {
        guard let rawURL = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty else {
            return nil
        }

        let decodedURL = HTMLEntityDecoder.decode(rawURL)
        guard let url = URL(string: decodedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }

        return url.absoluteString
    }

    private static func fallbackThumbnailURL(for link: SharedDocumentLink) -> String? {
        guard link.supportsAttachmentPreviewCard,
              let resourceID = link.resourceID,
              !resourceID.isEmpty else {
            return nil
        }

        return "https://drive.google.com/thumbnail?id=\(resourceID)&sz=w1600"
    }
}
