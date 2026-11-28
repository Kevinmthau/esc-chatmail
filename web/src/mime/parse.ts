// Gmail message parsing: headers, recursive content walk (with large-body
// indirection), embedded-HTML rescue, and attachments.
// Port of MessageProcessor.processGmailMessage / extractHeaders /
// extractContent.

import type { CalendarEventData } from '../db/types'
import { GmailApiError, isAccountScopedSyncAbort } from '../gmail/errors'
import type { GmailHeader, GmailMessage, GmailPart } from '../gmail/types'
import {
  addressTokens,
  displayNameInToken,
  extractDisplayName,
  extractEmail,
  mailboxAddress,
  normalizeEmail,
} from './address'
import { extractAttachments, type ParsedAttachment } from './attachments'
import { analyzeCalendarInvite } from './calendarInvite'
import { base64UrlDecodeToBytes, base64UrlDecodeToString, decodeTransferEncoding } from './decode'
import { fetchedBodyText } from './fetchedBody'
import { extractPlainTextFromHtml } from './htmlText'
import { extractMimeBody, resolvedMimeType } from './mimeBody'
import { extractDisplayText, extractHtmlFromRawSource } from './rawSource'
import { decodeRfc2047 } from './rfc2047Decoder'

export interface ParsedAddress {
  email: string
  name: string | null
}

export interface ParsedHeaders {
  subject: string | null
  /** Parsed From address; null when the header is absent or unparseable. */
  from: ParsedAddress | null
  /** Raw From header value (needed for newsletter sender-pattern scoring). */
  fromRaw: string | null
  to: ParsedAddress[]
  cc: ParsedAddress[]
  bcc: ParsedAddress[]
  replyTo: string | null
  inReplyTo: string | null
  references: string[]
  messageIdHeader: string | null
  listId: string | null
  listUnsubscribe: string | null
  listUnsubscribePost: string | null
  precedence: string | null
}

export interface ParsedMessage {
  id: string
  threadId: string
  headers: ParsedHeaders
  html: string | null
  plainText: string | null
  attachments: ParsedAttachment[]
  hasAttachments: boolean
  /** Epoch milliseconds. */
  internalDate: number
  labelIds: string[]
  snippet: string | null
  /** Calendar-invite verdict (mime/calendarInvite). */
  isLikelyCalendarInvite: boolean
  /** The invite's VEVENT; null when there is none or it did not parse. */
  calendarEvent: CalendarEventData | null
}

export interface ParseGmailMessageOptions {
  /**
   * Fetches a large body part (Gmail returns >~25KB parts with attachmentId
   * instead of inline data). Resolves to the base64url-encoded bytes.
   */
  fetchLargeBody?: (messageId: string, attachmentId: string) => Promise<string>
}

// MARK: - Headers

/**
 * All addresses in a recipient-style header value, token-aware (quoted
 * strings and angle brackets respected). Exported for conversation-identity
 * extraction, which must include EVERY From mailbox (iOS
 * makeConversationIdentity splits the whole raw header value).
 */
export function parseEmailAddresses(headerValue: string): ParsedAddress[] {
  const result: ParsedAddress[] = []
  const tokens = addressTokens(headerValue)
  for (const token of tokens) {
    const match = mailboxAddress(token, tokens.length === 1)
    if (match === null) continue
    result.push({
      email: normalizeEmail(match.email),
      name: displayNameInToken(token, match),
    })
  }
  return result
}

function extractHeaders(headers: readonly GmailHeader[]): ParsedHeaders {
  const parsed: ParsedHeaders = {
    subject: null,
    from: null,
    fromRaw: null,
    to: [],
    cc: [],
    bcc: [],
    replyTo: null,
    inReplyTo: null,
    references: [],
    messageIdHeader: null,
    listId: null,
    listUnsubscribe: null,
    listUnsubscribePost: null,
    precedence: null,
  }

  for (const header of headers) {
    switch (header.name.toLowerCase()) {
      case 'subject':
        // Subject is unstructured text, so the whole value is safe to decode
        // (unlike address headers, which are parsed first and decoded per
        // display-name phrase). Decode here, once: the calendar and newsletter
        // signals, the stored row, and the 'Fwd:' prefix check that routes
        // forwards all read this value, and an encoded subject hides that prefix.
        parsed.subject = decodeRfc2047(header.value)
        break
      case 'from': {
        parsed.fromRaw = header.value
        const email = extractEmail(header.value)
        if (email !== null) {
          parsed.from = {
            email: normalizeEmail(email),
            name: extractDisplayName(header.value),
          }
        }
        break
      }
      case 'to':
        parsed.to = parseEmailAddresses(header.value)
        break
      case 'cc':
        parsed.cc = parseEmailAddresses(header.value)
        break
      case 'bcc':
        parsed.bcc = parseEmailAddresses(header.value)
        break
      case 'reply-to':
        parsed.replyTo = header.value
        break
      case 'in-reply-to':
        parsed.inReplyTo = header.value
        break
      case 'references':
        parsed.references = header.value.split(/\s+/).filter((r) => r.length > 0)
        break
      case 'message-id':
        parsed.messageIdHeader = header.value
        break
      case 'list-unsubscribe':
        parsed.listUnsubscribe = header.value
        break
      case 'list-unsubscribe-post':
        parsed.listUnsubscribePost = header.value
        break
      case 'list-id':
        parsed.listId = header.value
        break
      case 'precedence':
        parsed.precedence = header.value
        break
      default:
        break
    }
  }

  return parsed
}

// MARK: - Content extraction

/**
 * Whether a part could carry raw email source with HTML embedded in it — the
 * only thing the embedded-HTML rescue is looking for. Mirrors
 * HTMLContentRecoveryService.canContainEmbeddedRawSourceHTML: textual parts
 * only, defaulting to true when the type is unknown.
 *
 * Without this gate the rescue decodes (and, for oversized parts, DOWNLOADS)
 * every binary attachment in an HTML-less message just to run a regex over it.
 */
function canContainEmbeddedRawSourceHtml(mimeType: string | null): boolean {
  if (mimeType === null) return true
  const normalized = mimeType.trim().toLowerCase()
  if (normalized.length === 0) return true
  return normalized.startsWith('text/') || normalized.startsWith('message/')
}

export class LargeBodyFetchError extends Error {
  readonly messageId: string
  readonly attachmentId: string

  constructor(messageId: string, attachmentId: string, options?: { cause?: unknown }) {
    super(`Could not fetch large body ${attachmentId} for message ${messageId}`, options)
    this.name = 'LargeBodyFetchError'
    this.messageId = messageId
    this.attachmentId = attachmentId
  }
}

function decodeBody(data: string, headers: readonly GmailHeader[] | undefined): string | null {
  const text = base64UrlDecodeToString(data)
  if (text === null) return null
  return decodeTransferEncoding(text, headers)
}

async function fetchLargeBodyContent(
  attachmentId: string,
  messageId: string,
  headers: readonly GmailHeader[] | undefined,
  fetchLargeBody: ParseGmailMessageOptions['fetchLargeBody'],
): Promise<string | null> {
  if (fetchLargeBody === undefined) return null
  try {
    const base64url = await fetchLargeBody(messageId, attachmentId)
    // The sender's own bytes, read by the part's charset (fetchedBody.ts).
    const bytes = base64UrlDecodeToBytes(base64url)
    if (bytes === null) return null
    return fetchedBodyText(bytes, headers)
  } catch (error) {
    // An auth, quota or cancellation condition proves nothing about this
    // message: it stays itself so the run aborts with no per-message verdict,
    // rather than spending the message's way toward the escape hatch.
    if (isAccountScopedSyncAbort(error)) throw error
    // A missing attachment is deterministic; malformed returned bytes are
    // handled by the decoder above. Everything else may recover later and
    // must prevent an incomplete message from being persisted.
    if (error instanceof GmailApiError && error.status === 404) return null
    throw new LargeBodyFetchError(messageId, attachmentId, { cause: error })
  }
}

/**
 * De-dupes large-body downloads within one message: `extractContent` and the
 * embedded-HTML rescue both walk the same tree, so an oversized text body would
 * otherwise be pulled twice (two `attachments.get` calls, 5 quota units and a
 * multi-MB buffer each).
 */
function memoizeLargeBodyFetch(
  fetchLargeBody: ParseGmailMessageOptions['fetchLargeBody'],
): MemoizedLargeBodyFetch {
  const inFlight = new Map<string, Promise<string>>()
  const memoKey = (messageId: string, attachmentId: string) => `${messageId}\u0000${attachmentId}`
  const fetch: ParseGmailMessageOptions['fetchLargeBody'] =
    fetchLargeBody === undefined
      ? undefined
      : (messageId, attachmentId) => {
          const existing = inFlight.get(memoKey(messageId, attachmentId))
          if (existing !== undefined) return existing
          const pending = fetchLargeBody(messageId, attachmentId)
          inFlight.set(memoKey(messageId, attachmentId), pending)
          return pending
        }
  return {
    fetch,
    holds: (messageId, attachmentId) => inFlight.has(memoKey(messageId, attachmentId)),
  }
}

interface MemoizedLargeBodyFetch {
  fetch: ParseGmailMessageOptions['fetchLargeBody']
  /** Whether a fetch of the part would be answered from the memo. */
  holds: (messageId: string, attachmentId: string) => boolean
}

/**
 * How many network fetches the embedded-HTML probe may issue for one message
 * (port of MessageProcessor.embeddedHTMLProbeFetchBudget): a part the memo
 * holds costs nothing. This memo holds every fetch it started, a rejected one
 * included, where iOS's keeps successes up to 2 MiB and deterministic
 * failures, so a part iOS fetches again is free here; both count the fetches
 * the probe itself issues. A message with no HTML and many unnamed text parts
 * made one attachments.get per part (architecture review 2026-11,
 * gap-message-shape-extremes#6).
 */
export const EMBEDDED_HTML_PROBE_FETCH_BUDGET = 8

/**
 * The probe's fetches for one message (port of MessageProcessor.ProbeFetchBudget):
 * a part the memo holds costs nothing, any other spends one, and a fetch asked
 * for once none is left is refused and ends the probe.
 */
class ProbeFetchBudget {
  private remaining: number
  spent = false

  constructor(
    fetches: number,
    private readonly memo: MemoizedLargeBodyFetch,
  ) {
    this.remaining = Math.max(0, fetches)
  }

  admitsFetch(messageId: string, attachmentId: string): boolean {
    if (this.memo.holds(messageId, attachmentId)) return true
    if (this.remaining <= 0) {
      this.spent = true
      return false
    }
    this.remaining -= 1
    return true
  }
}

interface ExtractedMessageContent {
  html: string | null
  plainText: string | null
}

function normalizedPlainTextBody(plainText: string | null): string | null {
  if (plainText === null) return null
  const normalized = extractDisplayText(plainText).trim()
  return normalized.length === 0 ? null : normalized
}

async function extractContent(
  part: GmailPart,
  messageId: string,
  injectedFetchLargeBody: ParseGmailMessageOptions['fetchLargeBody'],
): Promise<ExtractedMessageContent> {
  const memo = memoizeLargeBodyFetch(injectedFetchLargeBody)
  const fetchLargeBody = memo.fetch

  const decodedBody = async (current: GmailPart): Promise<string | null> => {
    if (current.body?.data !== undefined) {
      return decodeBody(current.body.data, current.headers)
    }

    if (current.body?.attachmentId !== undefined) {
      return fetchLargeBodyContent(
        current.body.attachmentId,
        messageId,
        current.headers,
        fetchLargeBody,
      )
    }

    return null
  }

  // Every leaf the body takes, a continuation segment's included, is decoded
  // or fetched under fetchLargeBodyContent's contract: a transient failure
  // throws, and only a 404 leaves that one part out (mimeBody.ts).
  const extracted: ExtractedMessageContent = await extractMimeBody(part, decodedBody)

  if (extracted.html === null) {
    const probeBudget = new ProbeFetchBudget(EMBEDDED_HTML_PROBE_FETCH_BUDGET, memo)
    extracted.html = await extractEmbeddedHtmlFromTextualBodies(
      part,
      messageId,
      fetchLargeBody,
      probeBudget,
    )
  }

  return { html: extracted.html, plainText: normalizedPlainTextBody(extracted.plainText) }
}

async function extractEmbeddedHtmlFromTextualBodies(
  part: GmailPart,
  messageId: string,
  fetchLargeBody: ParseGmailMessageOptions['fetchLargeBody'],
  probeBudget: ProbeFetchBudget,
): Promise<string | null> {
  // A spent budget fetches nothing more, like a probe that found no HTML (the
  // main walk already gave the message its body); candidates that cost no fetch,
  // inline data and parts the memo holds, are still read.
  // A file is never a body slot, so it can never hold the message's embedded
  // HTML, and decoding it would mean pulling the whole file
  // (HTMLContentRecoveryService.collectHTMLCandidates returns [] here too).
  // A container with a filename is a file too, as on iOS, so the probe does
  // not walk into it.
  if (isProbeFilePart(part)) return null

  // The main walk already decided the message's body, so a probe fetch that
  // fails must not fail the message (iOS extractEmbeddedHTMLFromTextualBodies):
  // it yields nothing, and only an account-scoped abort propagates.
  let decodedText: string | null = null
  try {
    decodedText = await decodedTextualBody(part, messageId, fetchLargeBody, probeBudget)
  } catch (error) {
    if (isAccountScopedSyncAbort(error)) throw error
  }
  if (decodedText !== null) {
    const extractedHtml = extractHtmlFromRawSource(decodedText)
    if (extractedHtml !== null) {
      const trimmed = extractedHtml.trim()
      if (trimmed.length > 0) {
        return trimmed
      }
    }
  }

  for (const subpart of part.parts ?? []) {
    const html = await extractEmbeddedHtmlFromTextualBodies(
      subpart,
      messageId,
      fetchLargeBody,
      probeBudget,
    )
    if (html !== null) {
      return html
    }
  }

  return null
}

/**
 * A file by MIME semantics, whatever its type, a container included: a
 * filename or an `attachment` disposition (port of
 * `MIMEBodyExtractor.isAttachmentContentPart`, which iOS's probe asks).
 * `isAttachmentPart` leaves a container out and counts a Content-ID image,
 * which suits attachment rows, not the probe.
 */
function isProbeFilePart(part: GmailPart): boolean {
  if ((part.filename?.trim() ?? '') !== '') return true
  const disposition = part.headers?.find((h) => h.name.toLowerCase() === 'content-disposition')
  return disposition?.value.toLowerCase().includes('attachment') === true
}

async function decodedTextualBody(
  part: GmailPart,
  messageId: string,
  fetchLargeBody: ParseGmailMessageOptions['fetchLargeBody'],
  probeBudget: ProbeFetchBudget,
): Promise<string | null> {
  if (!canContainEmbeddedRawSourceHtml(resolvedMimeType(part))) return null

  if (part.body?.data !== undefined) {
    return decodeBody(part.body.data, part.headers)
  }

  if (part.body?.attachmentId !== undefined) {
    // A part the memo holds costs nothing; any other spends one fetch of the budget.
    if (!probeBudget.admitsFetch(messageId, part.body.attachmentId)) return null
    return fetchLargeBodyContent(part.body.attachmentId, messageId, part.headers, fetchLargeBody)
  }

  return null
}

// MARK: - Entry point

/**
 * Parses a Gmail API message into headers, bodies, and attachments.
 * Returns null when the message carries no payload/headers (mirrors the iOS
 * guard in processGmailMessage).
 */
export async function parseGmailMessage(
  msg: GmailMessage,
  opts: ParseGmailMessageOptions = {},
): Promise<ParsedMessage | null> {
  const payload = msg.payload
  if (payload === undefined || payload.headers === undefined) {
    return null
  }

  const headers = extractHeaders(payload.headers)

  let internalDate = Date.now()
  if (msg.internalDate !== undefined) {
    const parsed = Number(msg.internalDate)
    if (Number.isFinite(parsed)) {
      internalDate = parsed
    }
  }

  const content = await extractContent(payload, msg.id, opts.fetchLargeBody)

  let plainText = content.plainText
  if (plainText === null && content.html !== null) {
    const extracted = extractPlainTextFromHtml(content.html).trim()
    plainText = extracted.length === 0 ? null : extracted
  }

  const attachments = extractAttachments(payload)
  const hasAttachments = attachments.length > 0

  const calendar = analyzeCalendarInvite({
    payload,
    subject: headers.subject,
    snippet: msg.snippet ?? null,
    bodyText: plainText,
  })

  return {
    id: msg.id,
    threadId: msg.threadId,
    headers,
    html: content.html,
    plainText,
    attachments,
    hasAttachments,
    internalDate,
    labelIds: msg.labelIds ?? [],
    snippet: msg.snippet ?? null,
    isLikelyCalendarInvite: calendar.isLikelyCalendarInvite,
    calendarEvent: calendar.event,
  }
}
