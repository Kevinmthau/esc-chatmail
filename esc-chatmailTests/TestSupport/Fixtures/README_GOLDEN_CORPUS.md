# Golden Message Corpus

Fixture file: `golden_message_corpus.json`

Test harness: `GoldenCorpusReplayTests` in `esc-chatmailTests/Sync/MessageProcessorTests.swift`

## Purpose

Each fixture is a real regression example. Add a new case whenever message cleaning,
preview routing, newsletter scoring, or header decoding fails in production.

The web app's tests replayed this same JSON until `web/` was deleted on
2026-12-03 (`docs/mac-app-plan.md`, Phase 4). Notes that say "both platforms" or
"web" were written while it did; the iOS and Mac replay is what holds them now.

## Sections

- `plainTextQuoteCleanupCases`: raw plain text -> expected bubble text
- `htmlToBubbleTextCases`: raw HTML -> expected bubble text; an optional `senderName` and `senderEmail` give the From header a signature decision reads (`SignatureSender`), and a case without them has no sender
- `rawSourceHTMLRecoveryCases`: raw RFC822 source -> expected extracted HTML/rich-preview behavior
- `richHTMLDetectionCases`: raw HTML -> expected hasRichHTMLContent (used for preview routing)
- `displayPolicyCases`: all nine preview-routing inputs, including `isLikelyCalendarInvite`
- `conversationListSnippetCases`: conversation rollup snippet -> expected list-row snippet
- `cleanedSnippetCases`: HTML/plain/raw inputs -> ingest-owned cleaned snippet
- `conversationIdentityCases`: headers + aliases -> participants, fixed SHA-256 hash, type, and List-Id
- `newsletterDetectionCases`: newsletter score/classification expectations
- `rfc2047DecodingCases`: raw header value -> exactly decoded text (RFC 2047 encoded words)
- `addressShapedDisplayNameCases`: display name (and, where given, the participant's own address) -> whether it reads as an address, so it is never shown as a name
- `sanitizedDisplayNameCases`: raw header display name -> the name stored and shown (`sanitizeDisplayName`: RFC 2047 decoded, bidi controls stripped, wrapping quotes peeled)
- `bodyCharsetCases`: a fetched body part's charset label and bytes -> the text read

## Run

```bash
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/GoldenCorpusReplayTests'
```

## Workflow

1. Add a failing sample to the appropriate section.
2. Run the corpus replay test and confirm it fails.
3. Fix parser/policy logic.
4. Re-run corpus replay test and keep the fixture permanently.

## Identity and display contracts

`ConversationIdentityTests` replays `conversationIdentityCases` through the
production header path twice: raw headers through `makeConversationIdentity(from:)`,
and `MessageProcessor`'s parsed headers through the router's
`ConversationManager.createConversationIdentity`, which is what sync runs.
Address cases with a quoted name, a comment or an encoded name that holds an
address pin that the mailbox's own address is read.
The fixed hashes include Gmail normalization, self/BCC/Hide My Email exclusion,
malformed display-name brackets, and Swift Unicode ordering. These cases cover
participant identities (`listId: null`); the List-Id identity model is pinned by
`ConversationIdentityTests` itself.

`GoldenCorpusReplayTests` replays `cleanedSnippetCases` through MIME ingest.
The snippet and chat-preview pipelines remain separate. Calendar cases include
source, reply, and outgoing precedence so the ninth display-policy input cannot
be silently dropped. Swift takes those inputs in `MessageDisplayInput`.

`GoldenCorpusReplayTests.testRFC2047DecodingCorpusReplay` replays
`rfc2047DecodingCases` through `RFC2047Decoder.decode`. Results are
compared exactly, never through `normalize`, because whitespace between encoded
words is part of the contract (RFC 2047 §6.2). The test compares Unicode scalars,
because Swift's `String ==` is canonical equivalence and would accept a decoder
that normalized its output.

`GoldenCorpusReplayTests.testAddressShapedDisplayNameCorpusReplay` replays
`addressShapedDisplayNameCases` through `EmailNormalizer.isEmailAddressShapedDisplayName`
(the `forEmail:` overload where a case gives `email`). The rules are in
`EmailNormalizer+AddressShapedName.swift`.
Cases marked "the chosen line" record a decision, not a bug: an @ with no space
around it is an address's spelling, and a spaced @ (or a full-width ＠ or ﹫) before
a word with no dot is a name. `GoldenCorpusReplayTests.testSanitizedDisplayNameCorpusReplay`
replays `sanitizedDisplayNameCases` through `sanitizeDisplayName`, compared exactly.

The label families are read as the WHATWG Encoding Standard reads them, through
`WHATWGCharset`, so ISO-8859-1 is windows-1252 (0x92 is ’, not an invisible C1
control), shift_jis is Windows-31J, gb2312 is GB18030 and iso-2022-jp reads ①
(NEC row 13); those cases are pinned, with `cp932`, which WHATWG does not name,
read as shift_jis. An ASCII label is the one exception, read strictly in headers,
so 8-bit bytes under it fall to UTF-8. Other single-byte charsets (windows-1256,
koi8-r, iso-8859-7 and the like) are still CoreFoundation's and differ from
WHATWG, so the corpus holds none of them.

`GoldenCorpusReplayTests.testBodyCharsetCorpusReplay` replays `bodyCharsetCases`
(a label, bytes as hex, the text expected) through `BodyCharsetDecoder.decode`.
big5 and euc-kr stay out of it, because Node's ICU and browsers differed on their
bytes when the web app replayed it too; `MessageProcessorTransferDecodingTests`
pins them.

Run all of them, including identity:

```bash
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/GoldenCorpusReplayTests' -only-testing 'esc-chatmailTests/ConversationIdentityTests'
```
