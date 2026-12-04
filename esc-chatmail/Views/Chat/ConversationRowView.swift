import SwiftUI
import CoreData
import Combine

struct ConversationRowView: View {
    /// Maximum participants shown in the row's avatar stack and name rollup.
    /// This value is a `ParticipantRollupCache` key component — it must agree
    /// with `ChatViewModel.rollupMaxParticipants`, or the two surfaces silently
    /// fork the rollup cache (`ChatViewModelHeaderParticipantsTests`).
    private static let maxDisplayedParticipants = 4

    /// Use snapshot to avoid re-renders from unrelated Conversation property changes
    let snapshot: ConversationSnapshot

    private let currentUserEmail: String
    /// `currentUserEmail` normalized once at init so per-body key builds and
    /// self-participant filtering don't re-run `EmailNormalizer.normalize`.
    private let normalizedCurrentUserEmail: String
    private let participantLoader: ParticipantLoader
    private let conversationObjectID: NSManagedObjectID
    private let conversationContext: NSManagedObjectContext
    /// The row's sizes, spacing and fonts: `.iOS` in the iOS list, `.mac` in the Mac sidebar.
    /// Every list names its own, so neither platform gets the other's by default. The text
    /// column's padding sets the row height instead of a fixed frame, so rows grow with
    /// Dynamic Type as Messages' do.
    private let metrics: ConversationRowMetrics
    /// The row's colors: `.standard` unless the row sits on a selection fill, which only the
    /// Mac sidebar draws.
    private let palette: ConversationRowPalette

    /// Only the refresh counter may differ while the mounted row draws its previous answer.
    /// Keep the account and snapshot fields separate so a delimiter in a title cannot make
    /// two rows' display data compare equal.
    private struct ParticipantKey: Equatable {
        let objectID: NSManagedObjectID
        let context: ObjectIdentifier
        let currentUserEmail: String
        let participantHash: String?
        let storedTitle: String?
        let displayNameFingerprint: String
    }

    private struct ParticipantRequest: Equatable {
        let key: ParticipantKey
        let refreshToken: Int
    }

    private struct UncachedParticipantLoad {
        let request: ParticipantRequest
        let accountGeneration: ParticipantCacheAccountGenerationToken
        let info: ParticipantLoader.ParticipantInfo
    }

    private enum ParticipantTask: Equatable {
        case load(ParticipantRequest)
        case rememberCached(ParticipantRequest)
    }

    @State private var uncachedLoad: UncachedParticipantLoad?
    /// Bumped by `refreshParticipantInfoIfNeeded` so `participantInfoKey` changes after a
    /// `.personDisplayInfoDidChange` notification even when every snapshot field is
    /// unchanged — the key change re-triggers `.task(id:)` and reloads participant info
    /// with the contact's updated display data. Deliberate; introduced in 2b3bf9b
    /// ("Fix stale sender display names").
    @State private var participantRefreshToken = 0

    @MainActor
    init(
        snapshot: ConversationSnapshot,
        conversationObjectID: NSManagedObjectID,
        conversationContext: NSManagedObjectContext,
        currentUserEmail: String,
        participantLoader: ParticipantLoader,
        metrics: ConversationRowMetrics,
        palette: ConversationRowPalette = .standard
    ) {
        self.snapshot = snapshot
        self.currentUserEmail = currentUserEmail
        self.normalizedCurrentUserEmail = EmailNormalizer.normalize(currentUserEmail)
        self.participantLoader = participantLoader
        self.conversationObjectID = conversationObjectID
        self.conversationContext = conversationContext
        self.metrics = metrics
        self.palette = palette
    }

    /// The text column's leading edge, where the row's separator starts, as in
    /// Messages. By default a List separator starts at the row's first `Text`,
    /// which is the initials monogram of an avatar without a photo, so those rows'
    /// separators ran in under the avatar. The row's root reads this guide into
    /// `listRowSeparatorLeading`, which overrides anything the avatar contributes.
    private enum TextColumnLeadingAlignmentID: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[HorizontalAlignment.leading]
        }
    }

    private static let textColumnLeading = HorizontalAlignment(TextColumnLeadingAlignmentID.self)

    var body: some View {
        // The full, current entry alone can satisfy the load.
        let loadsParticipantInfo = ConversationRowPolicy.shouldLoadParticipantInfo(
            conversationType: snapshot.conversationType
        )
        let infoKey = participantInfoKey
        let cachedFull = loadsParticipantInfo ? cachedParticipantInfo(includePhotos: true) : nil
        // resolvedParticipantInfo's first branch returns the full entry on a hit, so the
        // base entry is consulted only on a full miss — an eager base lookup would defeat
        // the rollup cache's fast path.
        let info = loadsParticipantInfo
            ? ConversationRowPolicy.resolvedParticipantInfo(
                cachedFull: cachedFull,
                cachedBase: cachedParticipantInfo(includePhotos: false),
                uncached: uncachedParticipantInfo(for: infoKey),
                holdingAcrossRefresh: uncachedLoad?.request.refreshToken != infoKey.refreshToken
                    ? displayedParticipantInfo(for: infoKey.key) : nil,
                lastKnown: Self.lastKnownParticipantInfo(
                    snapshot: snapshot,
                    conversationObjectID: conversationObjectID,
                    currentUserEmail: currentUserEmail,
                    participantLoader: participantLoader
                )
            )
            : nil
        let fallbackName = fallbackDisplayName
        let displayName = ConversationRowPolicy.resolvedDisplayName(
            conversationType: snapshot.conversationType,
            storedDisplayName: fallbackName,
            participantInfo: info
        )
        let participantNames = ConversationRowPolicy.resolvedAvatarDisplayNames(
            conversationType: snapshot.conversationType,
            participantInfo: info
        )
        let avatarPhotos = ConversationRowPolicy.resolvedAvatarPhotos(
            conversationType: snapshot.conversationType,
            participantInfo: info
        )
        let showsGroupAvatar = ConversationRowPolicy.resolvedShowsGroupAvatar(
            snapshotShowsGroupAvatar: snapshot.showsGroupAvatar,
            conversationType: snapshot.conversationType,
            participantInfo: info
        )
        let participantTask: ParticipantTask?
        if needsParticipantLoad(loadsParticipantInfo: loadsParticipantInfo, cachedFull: cachedFull, infoKey: infoKey) {
            participantTask = .load(infoKey)
        } else if cachedFull != nil, uncachedParticipantInfo(for: infoKey) == nil {
            // A re-mounted row may first draw a cache hit without ever running its own load.
            participantTask = .rememberCached(infoKey)
        } else {
            participantTask = nil
        }
        let rowContent = HStack(spacing: metrics.avatarToTextSpacing) {
            HStack(spacing: metrics.unreadIndicatorToAvatarSpacing) {
                // Unread indicator with fixed width container
                ZStack {
                    if snapshot.inboxUnreadCount > 0 {
                        Circle()
                            .fill(palette.unreadIndicator)
                            .frame(width: metrics.unreadIndicatorDiameter, height: metrics.unreadIndicatorDiameter)
                    }
                }
                .frame(width: metrics.unreadIndicatorDiameter, height: metrics.unreadIndicatorDiameter)
                // Said in the row's value (`ConversationRowAccessibilityPolicy`).
                .accessibilityHidden(true)

                // Avatar stack
                AvatarStackView(
                    alignedAvatarPhotos: avatarPhotos,
                    participants: participantNames,
                    showsGroupAvatar: showsGroupAvatar,
                    fallbackDisplayText: fallbackName,
                    diameter: metrics.avatarDiameter,
                    groupColors: palette.groupAvatar
                )
                    .frame(width: metrics.avatarDiameter, height: metrics.avatarDiameter)
                    // Initials or a photo; the name beside it says who it is.
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: metrics.titleToPreviewSpacing) {
                // Top row: Name, date, and chevron
                HStack {
                    HStack(spacing: 4) {
                        if snapshot.pinned {
                            Image(systemName: "pin.fill")
                                .font(.footnote)
                                .foregroundColor(palette.pin)
                                // Said in the row's value.
                                .accessibilityHidden(true)
                        }

                        Text(displayName)
                            .font(metrics.titleFont)
                            // Nil in the standard palette, which leaves the name's color to
                            // the row's surroundings, as before the row had a palette.
                            .foregroundColor(palette.title)
                            .lineLimit(1)
                    }

                    Spacer()

                    HStack(spacing: metrics.timestampToChevronSpacing) {
                        if let date = snapshot.lastMessageDate {
                            ConversationRowTimestamp(date: date)
                                .font(metrics.secondaryTextFont)
                                .foregroundColor(palette.secondaryText)
                                // One line, so the timestamp never makes its row
                                // alone taller: beside a long title the stack can
                                // give it less than its width, and at accessibility
                                // text sizes "Yesterday" wrapped. It truncates there
                                // instead. It takes no layout priority: kept whole,
                                // it could leave a long title only an ellipsis at
                                // the largest sizes.
                                .lineLimit(1)
                        }

                        if metrics.showsChevron {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(palette.chevron)
                                .accessibilityHidden(true)
                        }
                    }
                }

                // Bottom row: snippet only. Both lines are reserved so a
                // one-line preview keeps the full row height, as in Messages.
                Text(ConversationRowPolicy.previewText(snippet: snapshot.snippet))
                    .font(metrics.secondaryTextFont)
                    .foregroundColor(palette.secondaryText)
                    .lineLimit(2, reservesSpace: true)
            }
            // On the text column, not the row, so the avatar and unread dot stay centered
            // on the full row height.
            .padding(.top, metrics.textColumnTopPadding)
            .padding(.bottom, metrics.textColumnBottomPadding)
            .alignmentGuide(Self.textColumnLeading) { $0[.leading] }
        }
        .padding(.leading, metrics.rowLeadingPadding)
        .padding(.trailing, metrics.rowTrailingPadding)
        .alignmentGuide(.listRowSeparatorLeading) { $0[Self.textColumnLeading] }

        return rowContent
            // One element for VoiceOver: the name, the date and the preview, as drawn, and
            // the unread and pinned state the dot and the pin show
            // (`ConversationRowAccessibilityPolicy`; architecture review 2026-11,
            // gap-accessibility-architecture#1). Modifiers only, always applied: they change
            // neither the row's layout nor its structure. The iOS list adds its traits at its
            // call site; the Mac sidebar's table row is selectable by itself.
            .accessibilityElement(children: .combine)
            .accessibilityValue(ConversationRowAccessibilityPolicy.value(
                isUnread: snapshot.inboxUnreadCount > 0,
                isPinned: snapshot.pinned
            ))
            // Voice Control matches what is said to the element's label, which is now the
            // whole row (name, date and preview): "Tap Swift Evolution" needs the name alone.
            .accessibilityInputLabels([Text(displayName)])
            .task(id: participantTask) {
                guard let participantTask else { return }
                await updateContactInfo(for: participantTask)
            }
            .onReceive(NotificationCenter.default.publisher(for: .personDisplayInfoDidChange).receive(on: DispatchQueue.main)) { notification in
                refreshParticipantInfoIfNeeded(for: notification)
            }
    }

    private var participantInfoKey: ParticipantRequest {
        ParticipantRequest(key: ParticipantKey(
            objectID: conversationObjectID,
            context: ObjectIdentifier(conversationContext),
            currentUserEmail: normalizedCurrentUserEmail,
            participantHash: snapshot.participantHash,
            storedTitle: snapshot.displayNameHint,
            displayNameFingerprint: snapshot.participantDisplayNameFingerprint
        ), refreshToken: participantRefreshToken)
    }

    /// Single rollup-cache accessor for this row; `includePhotos` selects between the
    /// base and full cache entries so the two lookups cannot drift in their other
    /// arguments.
    private func cachedParticipantInfo(includePhotos: Bool) -> ParticipantLoader.ParticipantInfo? {
        participantLoader.cachedParticipantInfo(
            conversationObjectID: conversationObjectID,
            participantHash: snapshot.participantHash,
            currentUserEmail: currentUserEmail,
            maxParticipants: Self.maxDisplayedParticipants,
            fallbackDisplayName: snapshot.displayNameHint,
            includePhotos: includePhotos,
            participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
        )
    }

    @MainActor
    private static func lastKnownParticipantInfo(
        snapshot: ConversationSnapshot,
        conversationObjectID: NSManagedObjectID,
        currentUserEmail: String,
        participantLoader: ParticipantLoader
    ) -> ParticipantLoader.ParticipantInfo? {
        participantLoader.lastKnownParticipantInfo(
            conversationObjectID: conversationObjectID,
            participantHash: snapshot.participantHash,
            currentUserEmail: currentUserEmail,
            maxParticipants: maxDisplayedParticipants,
            fallbackDisplayName: snapshot.displayNameHint,
            participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
        )
    }

    /// The name a conversation's row shows, read as the row reads it: the participants' names
    /// from the rollup cache the row filled (`ConversationRowPolicy.resolvedDisplayName`), and
    /// otherwise the row's fallback, the stored title or the participants' addresses. For the
    /// lists' questions about a row (`ConversationRowSwipePolicy.SpamReportRequest`), so the
    /// question names what the row says.
    ///
    /// HONEST SCOPE: this is the fallback wherever the cache holds nothing, while the row shows
    /// its own previous result. This includes a row with no participant hash, a refresh
    /// after an invalidation, or a load whose dependencies changed before it finished. The list warms its aliases
    /// before the first window so that first read doesn't invalidate the first rows' loads.
    @MainActor
    static func displayedName(
        snapshot: ConversationSnapshot,
        conversationObjectID: NSManagedObjectID,
        currentUserEmail: String,
        participantLoader: ParticipantLoader
    ) -> String {
        let info: ParticipantLoader.ParticipantInfo?
        if ConversationRowPolicy.shouldLoadParticipantInfo(conversationType: snapshot.conversationType) {
            info = lastKnownParticipantInfo(
                snapshot: snapshot,
                conversationObjectID: conversationObjectID,
                currentUserEmail: currentUserEmail,
                participantLoader: participantLoader
            )
        } else {
            info = nil
        }
        return ConversationRowPolicy.resolvedDisplayName(
            conversationType: snapshot.conversationType,
            storedDisplayName: fallbackDisplayName(
                snapshot: snapshot,
                normalizedCurrentUserEmail: EmailNormalizer.normalize(currentUserEmail)
            ),
            participantInfo: info
        )
    }

    /// The previous refresh may supply the pixels, but only an exact request can satisfy a load.
    private func displayedParticipantInfo(for key: ParticipantKey) -> ParticipantLoader.ParticipantInfo? {
        guard let uncachedLoad, uncachedLoad.request.key == key, uncachedLoad.accountGeneration.isActive else {
            return nil
        }
        return uncachedLoad.info
    }

    private func uncachedParticipantInfo(for request: ParticipantRequest) -> ParticipantLoader.ParticipantInfo? {
        guard uncachedLoad?.request == request else { return nil }
        return displayedParticipantInfo(for: request.key)
    }

    private var fallbackDisplayName: String {
        Self.fallbackDisplayName(snapshot: snapshot, normalizedCurrentUserEmail: normalizedCurrentUserEmail)
    }

    private static func fallbackDisplayName(
        snapshot: ConversationSnapshot,
        normalizedCurrentUserEmail: String
    ) -> String {
        PersonDisplayNameResolver.displayFallbackConversationName(
            hint: snapshot.displayNameHint,
            participantEmails: nonSelfParticipantEmails(
                snapshot: snapshot,
                normalizedCurrentUserEmail: normalizedCurrentUserEmail
            )
        )
    }

    private static func nonSelfParticipantEmails(
        snapshot: ConversationSnapshot,
        normalizedCurrentUserEmail: String
    ) -> [String] {
        // Snapshot emails are already normalized (ConversationSnapshot.participantFields(from:)
        // stores EmailNormalizer.normalize output, which is idempotent), so compare them
        // against the once-normalized current-user email without re-normalizing each one.
        snapshot.participantEmails.filter { email in
            email != normalizedCurrentUserEmail
        }
    }

    /// Whether the async participant load should run, given the participant data already
    /// resolved by this body evaluation (so the check adds no extra cache lookups).
    private func needsParticipantLoad(
        loadsParticipantInfo: Bool,
        cachedFull: ParticipantLoader.ParticipantInfo?,
        infoKey: ParticipantRequest
    ) -> Bool {
        guard loadsParticipantInfo else {
            return false
        }

        if snapshot.participantHash?.isEmpty == false {
            return cachedFull == nil
        }

        return uncachedParticipantInfo(for: infoKey) == nil
    }

    private func updateContactInfo(for task: ParticipantTask) async {
        guard let generation = await participantLoader.captureAccountGeneration(),
              !Task.isCancelled else { return }
        let request: ParticipantRequest
        let info: ParticipantLoader.ParticipantInfo
        switch task {
        case .rememberCached(let cachedRequest):
            // Read again inside this account generation before keeping row-local photo bytes.
            guard let cached = cachedParticipantInfo(includePhotos: true) else { return }
            request = cachedRequest
            info = cached
        case .load(let loadRequest):
            request = loadRequest
            // If this mount started on an expired entry, it too may be drawn across a
            // broadcast while its first load is suspended. A hashless row has no such entry.
            if displayedParticipantInfo(for: request.key) == nil,
               let lastKnown = Self.lastKnownParticipantInfo(
                   snapshot: snapshot, conversationObjectID: conversationObjectID,
                   currentUserEmail: currentUserEmail, participantLoader: participantLoader
               ) {
                uncachedLoad = UncachedParticipantLoad(request: request, accountGeneration: generation, info: lastKnown)
            }
            info = await participantLoader.loadParticipants(
                from: conversationObjectID,
                in: conversationContext,
                currentUserEmail: currentUserEmail,
                maxParticipants: Self.maxDisplayedParticipants,
                participantHash: snapshot.participantHash,
                fallbackDisplayName: snapshot.displayNameHint,
                participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
            )
        }
        guard !Task.isCancelled, request == participantInfoKey, generation.isActive else { return }
        uncachedLoad = UncachedParticipantLoad(request: request, accountGeneration: generation, info: info)
    }

    private func refreshParticipantInfoIfNeeded(for notification: Notification) {
        guard ConversationRowPolicy.shouldLoadParticipantInfo(
            conversationType: snapshot.conversationType
        ) else {
            return
        }

        let changedEmails = PersonDisplayInfoChangeNotification.emails(from: notification)
        guard changedEmails.isEmpty || !Set(snapshot.participantEmails).isDisjoint(with: changedEmails) else {
            return
        }

        participantRefreshToken &+= 1
    }
}
