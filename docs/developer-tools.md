# Developer Tools (email debugging)

Use these tools to find out from the iPhone why an email renders badly. Open the message, choose Export Debug Report and share the file with whoever is debugging, a coding agent included. You need no browser and no Mac.

## Turning it on

Go to Settings → MushMail → Developer → **Developer Mode**. The setting is stored under `settingsApp.developerMode` (`DeveloperModePreferences`) and stays set between launches. A sign-out does not change it, because it is a setting of the device, not of the account.

With it off, the message menu is the same as without the feature. With it on, a long press on a message in a chat shows a **Developer Tools** submenu. Each item acts on that message only:

| Item | What it shows or exports |
|---|---|
| View Original HTML | The HTML body part of the message Gmail stores, decoded (transfer encoding, then charset). The app has done nothing else to it. |
| View Rendered HTML | The document the full-email reader hands to `WKWebView.loadHTMLString`. |
| View Raw Message | The whole RFC 822 message, headers and every MIME part. |
| Export Original (.eml) | The original's bytes, unchanged, through the share sheet. |
| Export Debug Report… | A `.zip` described below, full or redacted. |

The tools are on iOS only. The Mac's menu is unchanged.

## Where the email goes, and what each file shows

| Stage | Code | In the report |
|---|---|---|
| 1. The original arrives. Sync fetches `format=full` (parsed JSON parts), never the raw bytes. | `GmailAPIClient.getMessage`, `MessageFetcher` | `original.eml`, fetched on demand with `format=raw` (`GmailAPIClient.getRawMessage`) |
| 2. MIME is read. One walk picks the body leaves, then transfer and charset decoding. | `MIMEBodyExtractor`, `TransferEncodingDecoder`, `BodyCharsetDecoder` (from `MessageProcessor.processGmailMessage`) | `mime-structure.json`, `original.html`, `plaintext.txt` (the original read independently by `RawMIMEMessage`) |
| 3. The body is stored as a file under `Messages/`. | `HTMLContentHandler`, read back by `CanonicalEmailContentLoader` | `stored.html` |
| 4. The HTML is transformed: sanitized, wrapped, styles injected, `cid:` images resolved. | `HTMLContentLoader.prepareOriginalHTMLForCaching`, `HTMLSanitizerService`, via `OriginalEmailSourceLoader` (the reader's `loadOriginalEmailSource`; Developer Tools reads it through `warmOriginalEmailSource`) | `rendered.html` |
| 5. The document is rendered. | `FullEmailReaderWebView` → `loadHTMLString(_:baseURL:)` with `FullInteractiveEmailWebView.baseURL` | `diagnostics.json` → `rendering` |

The chat bubble takes its own route from stage 3: text derivation, `RichContentVerdictResolver`, preview snapshots. The screenshot shows that bubble.

## The debug report

| File | Contents |
|---|---|
| `README.txt` | What each file is, and the pipeline above. |
| `original.eml` | The raw message, byte for byte. Full report only. |
| `original.html`, `plaintext.txt` | The original's body parts, decoded. |
| `stored.html` | What sync wrote to the device. |
| `rendered.html` | What the reader loads. |
| `headers.json` | The top-level headers, unfolded and RFC 2047-decoded. |
| `mime-structure.json` | The part tree: types, charsets, encodings, Content-IDs, byte ranges, decoded sizes, warnings. Also, for each part, whether the app's own quoted-printable rule would leave it undecoded. |
| `diagnostics.json` | How each charset was read. Metrics for each HTML stage (elements, http/https/data/cid references). The first point where original and stored differ, and where stored and rendered differ (offset, line, excerpts). `cid:` references with no part. Stored facts about the row (verdict, eviction, attachments). Any stage that could not be gathered. A list of findings. |
| `environment.json` | App and OS versions, device model, appearance, text size, contrast and motion settings, and the cache versions. |
| `screenshot.png` | The chat as drawn when the report was asked for. Full report only. |

To find where the app diverges from the original, start with `diagnostics.json` → `findings`, then `comparisons`. Stage files that match after line-ending normalisation are reported as equal.

## Privacy

- **The original is fetched only when you ask.** Nothing is fetched ahead, and nothing is uploaded. A file leaves the device only through the share sheet, to the destination you pick.
- **A warning comes before every export, and before sharing any source.** It says what the file contains.
- **The redacted report has no `original.eml` and no screenshot.** In what remains:
  - text is masked letter for letter and digit for digit, so layout and lengths survive;
  - addresses become stable placeholders;
  - URLs keep their scheme and extension, in any attribute that holds one;
  - the values of attributes that are not structural (`data-*`, `on*`, a sender's own) are masked, and so are unknown tag and attribute names and CDATA;
  - stage comparisons are worked out on the real text; only their excerpts are redacted;
  - filenames become `attachment-N.ext`;
  - non-structural header values become `[redacted]`.
  Redaction is heuristic. Read a report before sharing it where the mail is sensitive.
- **No credentials are included.** The report never holds a token, key or other account data: the snapshot it is built from (`MessageDebugSnapshot`) has no field for them. Only system labels are listed, never the account's own label names.
- **Files are written to `tmp/MessageDebugExports/<UUID>/`.** They are removed when the sheet closes, when they are more than 30 minutes old, and at sign-out (`AuthSession.clearMailDerivedCaches`).
- **The source viewer is native text.** It never renders or executes the source and never loads anything the source references.

## Turning an export into a regression fixture

1. Choose Export Original (.eml) on the message.
2. Replace any personal content in the file.
3. Drop it into `esc-chatmailTests/TestSupport/Fixtures/EML/` under a unique name.

`MessageDebugEMLFixtureTests` replays every file there. It checks that each one parses and comes back out of a debug package byte for byte. Add a named test beside it for what the message should do. `.gitattributes` keeps `.eml` bytes as they are (CRLF, 8-bit).

## Tests

```bash
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/RawMIMEParserTests' \
  -only-testing 'esc-chatmailTests/RawEmailMessageTests' \
  -only-testing 'esc-chatmailTests/DebugZipArchiveTests' \
  -only-testing 'esc-chatmailTests/MessageDebugRedactorTests' \
  -only-testing 'esc-chatmailTests/MessageDebugPackageBuilderTests' \
  -only-testing 'esc-chatmailTests/MessageDebugEMLFixtureTests' \
  -only-testing 'esc-chatmailTests/MessageDebugInspectorTests' \
  -only-testing 'esc-chatmailTests/MessageDebugExportDirectoryTests' \
  -only-testing 'esc-chatmailTests/SourceSyntaxHighlighterTests' \
  -only-testing 'esc-chatmailTests/SettingsAppPreferencesTests' \
  -only-testing 'esc-chatmailTests/MailDerivedCacheCleanupTests'
```

## Limitations

- **iOS only.** The Mac's message menu has no Developer Tools.
- **The screenshot shows the chat, not the full-email reader.** It is the key window, captured about 0.6 s after the menu closes.
- **`original.html` is read by `RawMIMEMessage`, an independent parser written for this report.** It is not the app's sync walk, so the two can disagree where a message is malformed, and that disagreement is itself a finding. The sync walk works from Gmail's `format=full` JSON, not from raw MIME.
- **`rendered.html` is the reader's own preparation**, from the same cache entry, read through `warmOriginalEmailSource`: local content only. It is asked only when an HTML body file is on the device. The reader itself fetches a missing or evicted body from Gmail, saves HTML found in a raw-source body, and tries a recovery when preparation refuses the HTML; any of those would change what is being inspected, so Developer Tools runs none of them. View Rendered HTML says so, and the report records the stage as not gathered. It is prepared for light appearance (`readerPreparedForDarkMode: false`).
- **Large sources are cut on screen**, at 2,000,000 characters, and lines are split at 1,000 characters. Share and Copy All take the whole file. Copy All warns first and puts the source on this device's pasteboard only, cleared after an hour.
- **The ZIP is stored, not compressed, and is not ZIP64.** Each entry is limited to 4 GB. Gmail caps a message at about 35 MB.
- **A message still being sent has no original yet.** For an optimistic send awaiting its echo, the original cannot be retrieved: the report records why, and the other stages are still included.
