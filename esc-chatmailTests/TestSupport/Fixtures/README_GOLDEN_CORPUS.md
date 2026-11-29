# Golden Message Corpus

Fixture file: `golden_message_corpus.json`

Test harness: `GoldenCorpusReplayTests` in `esc-chatmailTests/Sync/MessageProcessorTests.swift`

## Purpose

Each fixture is a real regression example. Add a new case whenever message cleaning,
preview routing, newsletter scoring, or header decoding fails in production.

The web tests import this same JSON through the `@fixtures` alias. MIME replay
lives in `web/src/mime/corpus.golden.test.ts`, display-policy and rich-HTML replay
in `web/src/lib/displayPolicy.test.ts`, and list-snippet replay in
`web/src/rollup/rollup.test.ts`. RFC 2047 replay is also in
`web/src/mime/corpus.golden.test.ts`. Keep expected results shared across platforms;
changes under `Fixtures/` also trigger web CI.

## Sections

- `plainTextQuoteCleanupCases`: raw plain text -> expected bubble text
- `htmlToBubbleTextCases`: raw HTML -> expected bubble text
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

From `web/`:

```bash
corepack pnpm test src/mime/corpus.golden.test.ts src/lib/displayPolicy.test.ts src/rollup/rollup.test.ts
```

## Workflow

1. Add a failing sample to the appropriate section.
2. Run the corpus replay test and confirm it fails.
3. Fix parser/policy logic.
4. Re-run corpus replay test and keep the fixture permanently.

## Shared identity and display contracts

`ConversationIdentityTests` and `web/src/identity/participantSet.test.ts` replay
`conversationIdentityCases` through each platform's production header path
(on iOS twice: raw headers through `makeConversationIdentity(from:)`, and
`MessageProcessor`'s parsed headers through the router's
`ConversationManager.createConversationIdentity`, which is what sync runs).
Address cases with a quoted name, a comment or an encoded name that holds an
address pin that both platforms read the mailbox's own address.
The fixed hashes include Gmail normalization, self/BCC/Hide My Email exclusion,
malformed display-name brackets, and Swift Unicode ordering. These cases cover
participant identities (`listId: null`); the web app does not yet implement the
iOS List-Id identity model, so list grouping is not claimed as a shared contract.

`GoldenCorpusReplayTests` replays `cleanedSnippetCases` through MIME ingest;
`web/src/mime/corpus.golden.test.ts` replays the existing cleaned-snippet function.
The snippet and chat-preview pipelines remain separate. Calendar cases include
source, reply, and outgoing precedence so the ninth display-policy input cannot
be silently dropped. Swift takes those inputs in `MessageDisplayInput`, matching
the web value type.

`GoldenCorpusReplayTests.testRFC2047DecodingCorpusReplay` replays
`rfc2047DecodingCases` through `RFC2047Decoder.decode`, and
`web/src/mime/corpus.golden.test.ts` through `decodeRfc2047`. The two decoders
share no code, so this section is what keeps them from drifting. Results are
compared exactly, never through `normalize`, because whitespace between encoded
words is part of the contract (RFC 2047 §6.2). iOS compares Unicode scalars,
because Swift's `String ==` is canonical equivalence and would accept a decoder
that normalized its output.

`GoldenCorpusReplayTests.testAddressShapedDisplayNameCorpusReplay` replays
`addressShapedDisplayNameCases` through `EmailNormalizer.isEmailAddressShapedDisplayName`
(the `forEmail:` overload where a case gives `email`), and
`web/src/identity/normalizeEmail.test.ts` through its port. The rules are in
`EmailNormalizer+AddressShapedName.swift` and `web/src/identity/addressShapedName.ts`.
Cases marked "the chosen line" record a decision, not a bug: an @ with no space
around it is an address's spelling, and a spaced @ (or a full-width ＠ or ﹫) before
a word with no dot is a name. `GoldenCorpusReplayTests.testSanitizedDisplayNameCorpusReplay`
and the same web file replay `sanitizedDisplayNameCases` through each platform's
`sanitizeDisplayName`, compared exactly.

Both platforms read the label families iOS folds as the WHATWG Encoding
Standard reads them: web through `TextDecoder`, iOS through `WHATWGCharset`,
so ISO-8859-1 is
windows-1252 on both (0x92 is ’, not an invisible C1 control), shift_jis is
Windows-31J, gb2312 is GB18030 and iso-2022-jp reads ① (NEC row 13); those
cases are pinned, with `cp932`, which WHATWG does not name and web maps to
shift_jis (`web/src/mime/charsetLabel.ts`). An ASCII label is
the one exception, read strictly in headers on both, so 8-bit bytes under it
fall to UTF-8. Other single-byte charsets (windows-1256, koi8-r, iso-8859-7
and the like) are still CoreFoundation's on iOS and differ from WHATWG, so the
corpus holds none of them.

`GoldenCorpusReplayTests.testBodyCharsetCorpusReplay` replays `bodyCharsetCases`
(a label, bytes as hex, the text expected) through `BodyCharsetDecoder.decode`,
and `web/src/mime/fetchedBody.test.ts` through `decodeBodyCharset`. big5 and
euc-kr stay out of it, because Node's ICU and browsers differ on their bytes;
iOS pins them in `MessageProcessorTransferDecodingTests`.

Run all shared contracts, including identity:

```bash
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/GoldenCorpusReplayTests' -only-testing 'esc-chatmailTests/ConversationIdentityTests'
```

From `web/`:

```bash
corepack pnpm test src/identity/participantSet.test.ts src/identity/normalizeEmail.test.ts src/mime/corpus.golden.test.ts src/lib/displayPolicy.test.ts src/rollup/rollup.test.ts
```
