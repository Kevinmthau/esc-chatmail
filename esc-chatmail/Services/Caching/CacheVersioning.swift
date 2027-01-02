import Foundation

/// Central home for cache version constants (the perf plan's C6
/// prerequisite): a coordinated invalidation of derived-content caches is a
/// version bump here, in one place.
///
/// Caches whose keys embed a source signature (RenderedMessageCache,
/// HTMLContentResultCache) version implicitly through the signature and have
/// no constant here.
enum CacheVersioning {
    /// Versions persisted received-HTML bubble text. Bump when chat preview
    /// derivation output changes shape (classification, signature/quote
    /// removal) so `ChatPreviewRepair` re-derives stored previews. The
    /// in-memory caches need no constant: they start empty on every launch.
    /// The persisted rich-content verdict is versioned separately, by
    /// `richContentVerdictEpoch`: a cleanup change usually needs both bumped.
    ///
    /// What a bump costs: it re-arms a pass over every received row in the
    /// mailbox, each reading its stored HTML and deriving its preview again
    /// (`ChatPreviewRepair.receivedHTMLRederivation`). At S2, about 105k rows
    /// and 3 GB of bodies, estimated at 10 to 35 minutes of CPU and not
    /// measured (`docs/scalability-review.md`, version-bump-full-mailbox-rederivation).
    /// Since 2026-12-18 the pass also writes each row's `cleanedSnippet`: before, only
    /// ingest derived it, and a row synced before a cleanup fix kept the old text in
    /// its list line. It cost a second run of the cleanup until 2026-12-23, and now
    /// comes from the preview's own derivation.
    ///
    /// What a bump does not reach: the user's own mail, a row with only a plain-text
    /// body, and one whose body file was evicted or is missing. They keep the preview
    /// and the list line an earlier build stored until a refetch, so nothing may assume
    /// a stored `cleanedSnippet` equals the row's `chatPreviewText` on one line.
    /// It runs while the app is in use, 25 rows a lease, and stops under Low
    /// Power Mode or heat (`LaunchPassPowerPolicy`), so on an iPhone it spreads
    /// over sessions and days. It has no recency window: a bubble shows a stored
    /// preview as it is, so a row the pass has not reached keeps the old one.
    /// The 2026-12 joiner fix does not re-arm this mailbox-wide walk: stored
    /// previews retain the old text until refetched or a later bump.
    /// 2026-12-08: a name row with pronouns or a middle initial ("Avery R. Fenwick
    /// she/her/hers") and the titles Assistant and Paralegal join a trailing signature
    /// (`SignatureSignOffPolicy.nameWithoutTrailingPronouns`), so a firm's signature table
    /// below the sign-off is removed instead of kept as a contact table. Same day: a phone
    /// row that ends in the company's site is a contact row, and a wordmark logo on a row of
    /// its own between a signature's rows no longer keeps the signature
    /// (`EmailDOMQuoteRemover.isSignatureWordmark`).
    /// 2026-12-09: a WiseStamp signature, which has no wrapper class, is removed by the
    /// `ws-id` marker cell that closes its table, with WiseStamp's tracking pixel
    /// (`EmailDOMQuoteRemover.removeWiseStampSignatures`).
    /// 2026-12-11: a signature in a container of its own that opens with the sign-off and ends
    /// the message takes the rest of that container with it, below its contact rows (a
    /// notice, a wordmark, a disclaimer: `EmailDOMQuoteRemover.signOffContainerTail`), and a
    /// license row may name its jurisdiction and kind ("CA Agency License: 0K07565").
    /// 2026-12-12: an emphasized paragraph in that tail longer than a notice goes too when it
    /// is fine print (`EmailDOMQuoteRemover.isFinePrintThroughout`): the real broker's notice
    /// and disclaimer ran past the notice-size cap.
    /// 2026-12-18: the quote starts at whichever of the Outlook reference container and
    /// Outlook desktop's gray header block comes first in the message
    /// (`EmailDOMQuoteRemover.truncateAtStructuralBoundaries`), not at the container wherever
    /// it is: a desktop reply quoting a mobile one kept its quoted header and reply, and so
    /// its sender's signature.
    /// Same day, second change: a signature with no sign-off whose rows are in capitals is
    /// removed: a name and title joined by a bullet ("AVERY FENWICK • PRINCIPAL") is a title
    /// row (`SignatureSignOffPolicy.isStrongSupportLine`), a row of the company's sites
    /// ("NWHI.FUND • NWRG.COM") a contact row (`EmailDOMQuoteRemover.isBareHostContactLine`),
    /// and an address's label ("E  AFENWICK@NWRG.COM") goes with the address, so the phone
    /// before it on the row reads as one. The pass now re-derives `cleanedSnippet` as well.
    /// Quote detection reads such a row of sites as a contact row too, as it read one site.
    /// Third, from that change's code review: a bullet joins a name and a title only between
    /// two words, so a list item ("• Sales Update") above a contact block stays, and an
    /// address's label is never read from inside an address ("e.smith@…").
    /// 2026-12-19: an Exclaimer signature, which has no wrapper class, is removed by the
    /// hidden marker in a cell of its nested tables
    /// (`EmailDOMQuoteRemover.removeExclaimerSignatures`): the heuristic route reads each
    /// cell of such a row as a line and stops at a city's cells ("Fort Wayne," | "IN" |
    /// "46802", names changed). A signature
    /// wrapper inside a table's cell now leaves the output too
    /// (`EmailDOMQuoteRemover.invalidateSerializedAncestors`), and the list line keeps what
    /// a `font-size:0` wrapper holds (its own hidden-element rule, gone since 2026-12-23), where it had cut such a
    /// signature down to two rows run together.
    /// From that change's code review, before it shipped: whatever else the cleanup removes
    /// from below a table written with no `<tbody>` leaves the output as well (quoted
    /// history, a text marker's cut, a legal disclaimer, a footer), an Exclaimer nest that
    /// holds text above the marker's table or a typed cell is left alone, and the list line
    /// keeps an element whose `opacity` or `max-height` only starts with 0.
    /// 2026-12-20, from review comments on that change, after it merged: an Exclaimer nest
    /// is left alone as well where a picture stands above the marker's table that is neither
    /// icon-sized nor a wordmark (a screenshot in a row of its own went with the nest, and
    /// the bubble hid it), and a cell whose one word ends a sentence ("confirmed.") is typed.
    /// A row the version before derived in either shape lost that row with the signature.
    /// 2026-12-21: a city and state with no ZIP ("Sonoma, CA") directly under a signature's
    /// name or title and over its contact row is a postal row (`EmailDOMQuoteRemover.isCityStateRowUnderSignatureRow`):
    /// an Apple Mail signature with no sign-off, a name in capitals over the city, an email
    /// address and a "Cell:" row, stayed whole.
    /// Same day, second change: under a sign-off the author typed, the signature's block may
    /// hold its organization's name and an emphasized notice between the name and the contact
    /// rows (`EmailDOMQuoteRemover.isSignatureBannerLine`): a club's signature below "Best
    /// regards," and a first name, a bold promotion over the club's name and address, stayed whole.
    /// Third: a logo-sized image on a line of its own in the element of a strong signature's last
    /// row goes with it (`EmailDOMQuoteRemover.isSignatureLogo`): the club's crest closed the
    /// paragraph of its site, kept the signature whole, and the bubble showed the crest.
    /// 2026-12-22: the cleanup's meaningful-content check (`HTMLCleanupFallback`) reads `hidden`
    /// as an attribute's name (`HiddenElementRule.meaningfulContentRules`). An email laid out in
    /// `aria-hidden="true"` tables, or inside `overflow:hidden`, read as empty after every
    /// cleanup mode, so its text was derived from the uncleaned body, quotes and signature included.
    /// The check also reads a `style` by its declarations (`HiddenElementStyle`), so a cleanup that
    /// leaves only text hidden after a font name in quotes no longer counts as one that left content.
    /// 2026-12-23: the signature passes read who sent the message (`SignatureSender`). The
    /// sender's own name row, up to four rows it heads that no rule places, and the sender's own
    /// address beside a name or title make a contact block a signature; before, a title in no
    /// list, a label in a cell of its own or a name that reads as a street left the block whole.
    /// The list line comes from the preview's derivation (`ChatBubbleTextProcessingResult.listLine`),
    /// and neither holds text the email hides (`EmailDocument.visiblePlainText`). Titles are
    /// matched as words, a line of dashes over typed text cuts no more than a short tail
    /// (`SignatureDelimiterPolicy`), and the line model reads a hiding style by its declarations.
    /// An address that opens with a building's name ("One Example Plaza, New York, NY 10001") is a
    /// contact row, and a firm's row between a sign-off and the sender's own address goes with the
    /// contacts: a bank's signature stayed whole on those two rows. The quote is cut at Outlook on
    /// the web's reply header where that comes first (`EmailDOMQuoteRemover.firstOutlookReplyHeader`).
    /// 2026-12-30: two firms' Outlook templates are taken whole, a bank's and one with the sender's
    /// name in two scripts, which stayed whole with no sign-off above them (`FirmTemplateSignature`).
    /// 2027-01-01: the template in two scripts is taken as another of the firm's people fills it in,
    /// with the country's code written without its "+", "(MVPN)" after the extension and the address
    /// as a road over its district. Three rows no pattern named left the whole block in a reply.
    static let chatPreviewDerivationVersion = "2027-01-01-firm-template-rows-v1"

    /// Epoch of persisted rich-content verdicts (`RichContentVerdict.storedValue`,
    /// `Message.richContentVerdict`). Bump whenever `RichContentVerdictResolver`
    /// could answer differently for the same stored state: a change to
    /// `RichContentClassifier`, to the cleanup chain behind
    /// `ChatBubbleTextProcessor.cleanedHTMLForProcessing` (quote and signature
    /// removal), to `NewsletterFallbackText.looksLikeFallbackText`, to
    /// `RawEmailSourceSanitizer.extractHTMLText` or
    /// `ChatBubbleTextProcessor.containsHTMLTags`, or to the resolver's
    /// has-HTML-source rule.
    ///
    /// A bump makes every stored verdict read as unknown at once, so bubbles
    /// fall back to the loading pill rather than rendering the old code's
    /// answer, and re-arms the launch backfill, whose migration key embeds it
    /// (`ConversationLaunchRepairCoordinator.richContentVerdictBackfillMigrationKey`).
    /// A missed bump is not permanent either: a bubble load that disagrees with
    /// the stored verdict has it recomputed (`MessageBubbleLoader.loadContent`).
    ///
    /// What a bump costs: the backfill reads and classifies every received body
    /// of the last 90 days again (`RichContentVerdictBackfill.recencyWindow`), 10
    /// rows a lease, stopping under Low Power Mode or heat
    /// (`LaunchPassPowerPolicy`); older rows stay unknown until a bubble load
    /// stamps them. Not measured.
    /// Valid range 1...16383: the stored value is an Int16 holding `epoch * 2 + bit`.
    /// 6: `RawEmailSourceSanitizer.extractHTMLText` reads an inner part's bytes by its charset
    /// (gap-mime-decoding-i18n#1, its second step).
    /// 7: a person-to-person cover letter stays a bubble when the HTML around it is an
    /// invoice or statement (`RichContentClassifier.isPersonalCoverLetter`). The
    /// greeting has to open a line; "say hello Kevin" in a sentence does not qualify.
    /// The 2026-12 joiner fix reaches the classifier only in preserved sign-offs;
    /// only exact threshold margins can change, and disagreeing loads repair verdicts.
    /// 8: a hidden element ends the cover letter's greeting line. A name inside one is not
    /// its addressee, and the name's scan stops there, as the walk starts a new line there
    /// (it read on to the end of the message once per greeting, quadratic in its text).
    /// 9: signature removal reads a name row without its pronouns and a middle initial's
    /// period, and takes Assistant and Paralegal as titles, so more signatures leave the
    /// cleaned text the classifier measures; a phone row ending in the company's site and a
    /// wordmark between a signature's rows no longer keep a signature either.
    /// 10: a WiseStamp signature table and its tracking pixel leave the cleaned text.
    /// 11: a signature container's tail below its contact rows, and a license row naming
    /// its jurisdiction, leave the cleaned text.
    /// 12: a web page shared through Safari's Share ▸ Mail is rich however plain the page
    /// (`SharedLinkPreviewBuilder.isSharedPage`), so it reaches its link card.
    /// 13: fine-print paragraphs in a signature container's tail leave the cleaned text past
    /// a notice's size, up to `EmailDOMQuoteRemover.maximumFinePrintTailLength` together.
    /// 14: an email that delivers a sign-in or verification code is rich however short
    /// (`VerificationCodePreviewBuilder.isCodeMail`), so it reaches its card and its Copy button.
    /// 15: quoted history starts at the first of Outlook's reference container and gray header
    /// block, so a desktop reply quoting a mobile one leaves its quoted reply and its signature
    /// out of the cleaned text.
    /// 16: a signature in capitals with no sign-off (a name and title joined by a bullet, a row
    /// of the company's sites, a phone and a labeled address on one row) leaves the cleaned text.
    /// 17: from that change's code review, a list item opened by a bullet ("• Sales Update")
    /// above a contact block with no sign-off stays in the cleaned text.
    /// 18: an Exclaimer signature's nested tables, and whatever the cleanup removes from
    /// below a table written with no `<tbody>` (a signature wrapper, quoted history, a legal
    /// disclaimer, a footer), leave the cleaned text.
    /// 19: an Exclaimer nest that holds a picture above the marker's table, or a cell whose
    /// one word ends a sentence, stays in the cleaned text.
    /// 20: a signature whose city and state carry no ZIP leaves the cleaned text, and so does
    /// a signature's block whose organization's name and emphasized notice sit between a
    /// sign-off's name and the contact rows, and one whose last row's paragraph ends in its logo.
    /// 21: an email laid out in `aria-hidden="true"` tables or inside `overflow:hidden` is
    /// classified on its cleaned HTML: the meaningful-content check read it as empty and the
    /// cleanup was dropped (`HiddenElementRule.meaningfulContentRules`). The same check reads a
    /// `style` by its declarations (`HiddenElementStyle`).
    /// 22: a signature its sender's own name or address identifies leaves the cleaned text, and
    /// so the sender is an input of the verdict (`RichContentVerdictInputs.sender`). A delimiter
    /// line over typed text cuts no more than a short tail (`SignatureDelimiterPolicy`), and a hiding
    /// style is read by its declarations in the quote remover's line model and in the
    /// cover-letter test. An address that opens with a building's name is a contact row, and a
    /// firm's row between a sign-off and the sender's own address goes. Quoted history is cut at
    /// Outlook on the web's reply header where that comes first. The preview snapshot's version
    /// needs no bump: its key holds a digest of the HTML it drew.
    /// 23: two firms' templates leave the cleaned HTML, where the whole signature had counted toward
    /// the verdict (`FirmTemplateSignature`).
    /// 24: the template in two scripts leaves the cleaned HTML as another of the firm's people fills
    /// it in too, a road over its district among its rows, and its logo with it.
    /// 25: from that change's code review, the template's logo leaves the cleaned HTML where it has a
    /// paragraph of its own and a blank line opens the paragraph of the rows under it.
    static let richContentVerdictEpoch: Int16 = 25

    /// Embedded in email preview snapshot cache keys. Bump when the preview
    /// renderer's visual output changes, or what it keeps on disk does. v5: the
    /// renderer refuses loopback and LAN subresources (`EmailWebContentNetworkRuleSource`),
    /// and a snapshot stored before could show one. v6: snapshots earlier builds stored
    /// with an image missing, which they kept for seven days, are dropped
    /// (`EmailPreviewSnapshotResult.isComplete`). v7: an email that loads anything over http is
    /// rendered at an http base (`EmailSenderBaseURLResolver.documentBaseURL`), where its http
    /// images load; one stored before could lack a CSS background image the completeness probe
    /// does not count. v9: the layout width a card scales to leaves out `max-width`, `@media`
    /// blocks and HTML comments (`HTMLPreviewScaleCalculator.estimatedLayoutWidth`), so a card
    /// stored before could show its email at the 0.2 floor, beside a band of background. Only
    /// comments outside `<style>` and `<script>` are left out (inside, `<!--` is CSS text the
    /// browser applies), and an unclosed `<!--` leaves the rest of the email in place. A
    /// wrapped document's text that cannot fit its line also breaks there now
    /// (`HTMLDisplayWrapper`'s `overflow-wrap`). v10: the preview's widened body width is also its
    /// `min-width` (`HTMLPreviewScalingWrapper`), so an email whose body has an inline
    /// `width:100% !important` no longer fills half its card, clipped. v11: that floor is also on
    /// the `<body>` tag's own `style` (`HTMLPreviewBodyFloor`), so neither does one whose body
    /// marks its `min-width` important too. v12: in dark mode an email that sets its own colors is
    /// drawn on a light page (`HTMLPreviewPage`); one stored before could show white text on white.
    /// A snapshot also takes the appearance it asks for, not the system's. v13: in light mode too,
    /// an email that gives its page a background is drawn on it
    /// (`HTMLPreviewPage.setsPageBackground`); one stored before could show white text on the
    /// card's light page, or end in a band of it. v14: the sanitizer's output is written from
    /// the tree alone (`EmailDOMHTMLSanitizer.writtenFromTheTree`); one stored before could show
    /// a form field, a button or a frame the sanitizer had removed from a table's cell. And
    /// `<math>`, `<xmp>` and `<noembed>` leave the output: one stored before could be of the
    /// page a `<meta http-equiv="refresh">` written inside one had sent the web view to.
    static let previewSnapshotRendererVersion = "snapshot-v14"
}
