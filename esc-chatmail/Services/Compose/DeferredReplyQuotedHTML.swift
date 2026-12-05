import Foundation

/// Value-only inputs needed to recover the original HTML when MIME construction begins.
/// Capturing these on the managed-object context keeps Core Data out of background preflight.
struct ReplyQuotedHTMLSource: Codable, Equatable, Sendable {
    let messageId: String
    let bodyStorageURI: String?
    let bodyText: String?
    let senderEmail: String?
    let subject: String?

    /// Swift String equality folds canonically equivalent Unicode; approval works
    /// on the actual input, so a cache key must retain the byte distinction.
    func hasSameBytes(as other: Self) -> Bool {
        func same(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case let (lhs?, rhs?): return lhs.utf8.elementsEqual(rhs.utf8)
            default: return false
            }
        }
        return same(messageId, other.messageId) && same(bodyStorageURI, other.bodyStorageURI)
            && same(bodyText, other.bodyText) && same(senderEmail, other.senderEmail)
            && same(subject, other.subject)
    }
}

/// Owns the HTML loader used by one reply-context builder. Actor ownership keeps
/// synchronous sanitization off MainActor and serializes concurrent reply preflight.
actor ReplyQuotedHTMLResolver {
    typealias LoadHTML = @Sendable (ReplyQuotedHTMLSource) -> String?

    /// Configuration is immutable; each peer gets its own loader and cache.
    private final class PeerConfiguration: @unchecked Sendable {
        let make: (Bool) -> ReplyQuotedHTMLResolver
        init(_ make: @escaping (Bool) -> ReplyQuotedHTMLResolver) { self.make = make }
    }
    private nonisolated let peerConfiguration: PeerConfiguration

    private let contentLoader: HTMLContentLoader?
    private let customLoadHTML: LoadHTML?
    private struct Prepared {
        let source: ReplyQuotedHTMLSource
        let primary: Data
        let generation: HTMLContentAccountGeneration
        let html: String
    }
    private var prepared: Prepared?
    private var closed = false
    private static let maximumPrimaryBytes = 512 * 1024

    init(contentLoader: HTMLContentLoader, closed: Bool = false) {
        self.contentLoader = contentLoader
        self.customLoadHTML = nil
        self.closed = closed
        let template = contentLoader.makeReplyPeer()
        self.peerConfiguration = PeerConfiguration { closed in
            ReplyQuotedHTMLResolver(contentLoader: template.makeReplyPeer(), closed: closed)
        }
    }

    init(loadHTML: @escaping LoadHTML, closed: Bool = false) {
        self.contentLoader = nil
        self.customLoadHTML = loadHTML
        self.closed = closed
        self.peerConfiguration = PeerConfiguration { closed in
            ReplyQuotedHTMLResolver(loadHTML: loadHTML, closed: closed)
        }
    }

    nonisolated func makePeer(closed: Bool) -> ReplyQuotedHTMLResolver {
        peerConfiguration.make(closed)
    }

    func resolve(_ source: ReplyQuotedHTMLSource) -> String? {
        guard !closed else { return nil }
        if let customLoadHTML {
            return customLoadHTML(source)
        }

        if let contentLoader, let prepared,
           prepared.source.hasSameBytes(as: source),
           contentLoader.isAccountGenerationCurrent(prepared.generation),
           let currentPrimary = contentLoader.contentHandler.readPrimaryHTMLBytes(for: source.messageId, expectedGeneration: prepared.generation, maximumBytes: Self.maximumPrimaryBytes),
           currentPrimary == prepared.primary,
           contentLoader.isAccountGenerationCurrent(prepared.generation) {
            return prepared.html
        }
        prepared = nil

        guard let contentLoader, let generation = contentLoader.captureAccountGeneration() else { return nil }
        let html = contentLoader.loadReplyQuotedOriginalHTML(
            messageId: source.messageId,
            bodyStorageURI: source.bodyStorageURI,
            bodyText: source.bodyText,
            senderEmail: source.senderEmail,
            subject: source.subject
        )
        return contentLoader.isAccountGenerationCurrent(generation) ? html : nil
    }

    func prepare(_ source: ReplyQuotedHTMLSource) {
        guard !closed, !Task.isCancelled, let contentLoader,
              source.messageId.utf8.count <= Self.maximumPrimaryBytes,
              (source.bodyText?.utf8.count ?? 0) <= Self.maximumPrimaryBytes,
              (source.senderEmail?.utf8.count ?? 0) <= Self.maximumPrimaryBytes,
              (source.subject?.utf8.count ?? 0) <= Self.maximumPrimaryBytes,
              (source.bodyStorageURI?.utf8.count ?? 0) <= Self.maximumPrimaryBytes,
              let generation = contentLoader.captureAccountGeneration(),
              let primary = contentLoader.contentHandler.readPrimaryHTMLBytes(for: source.messageId, expectedGeneration: generation, maximumBytes: Self.maximumPrimaryBytes),
              let primaryHTML = String(data: primary, encoding: .utf8) else { return }
        if let prepared, prepared.source.hasSameBytes(as: source), prepared.primary == primary,
           prepared.generation == generation { return }
        prepared = nil
        guard let html = contentLoader.approveReplyQuotedPrimary(primaryHTML, source: source),
              html.utf8.count <= Self.maximumPrimaryBytes,
              !Task.isCancelled, !closed, contentLoader.isAccountGenerationCurrent(generation) else { return }
        prepared = Prepared(source: source, primary: primary, generation: generation, html: html)
    }

    func discardPrepared() { prepared = nil }

    func closeAndDrain() {
        closed = true
        prepared = nil
        contentLoader?.closeReplyResultCache()
    }
}

/// Weak ownership leaves composer lifetime authoritative while allowing account cleanup to drain it.
@MainActor
final class ReplyQuotedHTMLResolverRegistry {
    static let shared = ReplyQuotedHTMLResolverRegistry()
    private final class Entry {
        weak var resolver: ReplyQuotedHTMLResolver?
        init(_ resolver: ReplyQuotedHTMLResolver) { self.resolver = resolver }
    }
    private var entries: [Entry] = []
    private(set) var acceptsWork = true
    func register(_ resolver: ReplyQuotedHTMLResolver) {
        entries.removeAll { $0.resolver == nil }
        entries.append(Entry(resolver))
    }
    func closeAndDrain() async {
        acceptsWork = false
        let live = entries.compactMap(\.resolver)
        entries.removeAll()
        for resolver in live { await resolver.closeAndDrain() }
    }
    func reopenAccountWork() { acceptsWork = true }
}

struct DeferredReplyQuotedHTML: Sendable {
    let source: ReplyQuotedHTMLSource
    let resolver: ReplyQuotedHTMLResolver
    let preparation: Task<Void, Never>?

    init(source: ReplyQuotedHTMLSource, resolver: ReplyQuotedHTMLResolver, preparation: Task<Void, Never>? = nil) {
        self.source = source
        self.resolver = resolver
        self.preparation = preparation
    }

    func resolve() async -> String? {
        await preparation?.value
        return await resolver.resolve(source)
    }
}
