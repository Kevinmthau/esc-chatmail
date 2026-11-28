// Message persistence: async compute phase producing plain PersistPlan
// objects, then Dexie-only apply transactions. Port of MessagePersister*
// (Services/Sync/Persistence/) on the PersistPlan pattern: no network, crypto
// or parsing inside a transaction.

import { BlobQuotaExceededError, putBlob } from '@/db/blobs'
import { conversationMessagesQuery } from '@/db/conversationMessages'
import type { ChatmailDB } from '@/db/schema'
import type {
  AttachmentRow,
  ConversationRow,
  MessageRow,
  MsgParticipantRow,
  ParticipantKind,
  SendAsAlias,
} from '@/db/types'
import type { GmailHeader, GmailMessage, GmailPart } from '@/gmail/types'
import {
  isBetterDisplayNameForEmail,
  isEmailAddressShapedDisplayName,
  isHideMyEmailDisplayName,
  normalizeEmail,
} from '@/identity/normalizeEmail'
import {
  makeConversationIdentity,
  makeParticipantSetIdentity,
  type ConversationIdentity,
} from '@/identity/participantSet'
import {
  reinsertConversationShell,
  resolveConversation,
  shouldReactivateArchivedConversation,
  type ResolveSeed,
} from '@/identity/routing'
import { calculateNewsletterScore } from '@/mime/newsletter'
import { optimisticSendIdFromMessageId } from '@/outbox/mimeBuilder'
import { isLocalAttachmentId, matchLocalAttachment } from '@/outbox/outboundAttachments'
import { reconcileSyncedSendEcho } from '@/outbox/send'
import {
  LargeBodyFetchError,
  parseEmailAddresses,
  parseGmailMessage,
  type ParsedAddress,
  type ParsedHeaders,
  type ParseGmailMessageOptions,
} from '@/mime/parse'
import { createChatPreviewText, createCleanedSnippet, isForwardedSubject } from '@/mime/preview'
import {
  conversationPreview,
  EXCLUDED_MAILBOX_LABEL_IDS,
  rollupConversation,
} from '@/rollup/rollup'
import { mapWithConcurrency } from './concurrency'
import { resolveReplyFrom, type ReplyFromHeaders } from './replyFrom'

/**
 * The localModifiedAt conflict window: server label/unread writes are skipped
 * while a local user mutation is fresher than this (SyncConfig
 * .maxLocalModificationAge — the entire conflict model).
 */
export const LOCAL_MODIFICATION_MAX_AGE_MS = 30 * 60 * 1000

export interface PersistContext {
  /** Normalized identity aliases (self-removal from participant sets, isFromMe). */
  myAliases: ReadonlySet<string>
  /** Normalized addresses whose current Person is classified as Hide My Email. */
  hideMyEmailAddresses: ReadonlySet<string>
  /** Sendable aliases feeding reply-from resolution. */
  sendAsAliases: readonly SendAsAlias[]
  /**
   * Label ids from a successful labels fetch, used to scope label writes.
   * null OR empty means "lookup failed", NOT "no labels": message labels are
   * then applied as-is (iOS gotcha carried over verbatim).
   */
  knownLabelIds: ReadonlySet<string> | null
  fetchLargeBody?: ParseGmailMessageOptions['fetchLargeBody']
}

export interface PlannedAttachment {
  row: Omit<AttachmentRow, 'messageId'>
  /** Decoded bytes for inline data parts; stored in blobs at apply time. */
  inlineData: Uint8Array | null
}

export interface MessagePersistPlan {
  kind: 'message'
  /** conversationId is '' until apply resolves the conversation. */
  message: MessageRow
  bodyHtml: string | null
  participants: Array<Omit<MsgParticipantRow, 'pk' | 'messageId'>>
  /** Person upserts (normalized email → best display name seen, '' if none). */
  people: Array<{ email: string; displayName: string }>
  attachments: PlannedAttachment[]
  /** Fresh-epoch identity; used only if a new conversation must be minted. */
  identity: ConversationIdentity
  reactivateArchived: boolean
}

export type PersistPlan =
  | { kind: 'excluded'; id: string; label: string }
  | { kind: 'unprocessable'; id: string }
  | { kind: 'retryableFailure'; id: string }
  | MessagePersistPlan

export interface PersistApplyResult {
  /** Conversations whose derived state may be stale (need a rollup). */
  touchedConversationIds: Set<string>
  /** Message ids present in the store after apply (created or updated). */
  persistedMessageIds: Set<string>
  /** Message ids persisted without all durable inline attachment bytes. */
  retryableMessageIds: Set<string>
  /** Message ids deleted locally because they live in an excluded mailbox. */
  deletedMessageIds: Set<string>
}

// ---------------------------------------------------------------------------
// Compute phase
// ---------------------------------------------------------------------------

function rawHeaderValues(headers: readonly GmailHeader[] | undefined, name: string): string[] {
  if (headers === undefined) return []
  return headers.filter((h) => h.name.toLowerCase() === name).map((h) => h.value)
}

function buildReplyFromHeaders(msg: GmailMessage, labelIds: readonly string[]): ReplyFromHeaders {
  const headers = msg.payload?.headers
  const from = rawHeaderValues(headers, 'from')[0]
  const result: ReplyFromHeaders = {
    isSent: labelIds.includes('SENT'),
    to: rawHeaderValues(headers, 'to'),
    cc: rawHeaderValues(headers, 'cc'),
    xOriginalTo: rawHeaderValues(headers, 'x-original-to'),
    envelopeTo: rawHeaderValues(headers, 'envelope-to'),
    deliveredTo: rawHeaderValues(headers, 'delivered-to'),
  }
  if (from !== undefined) result.from = from
  return result
}

interface IdentityParticipants {
  emails: Set<string>
  displayNames: Record<string, string>
}

/** Every usable mailbox from the raw From header, falling back to the parser's primary sender. */
function fromParticipants(headers: ParsedHeaders): ParsedAddress[] {
  const entries = headers.fromRaw !== null ? parseEmailAddresses(headers.fromRaw) : []
  return entries.length > 0 ? entries : headers.from !== null ? [headers.from] : []
}

/**
 * From+To+Cc participant emails and display names for conversation identity.
 * BCC excluded; Hide-My-Email placeholder entries dropped entirely
 * (ConversationIdentity.extractEmailsWithDisplayNames). The From header is
 * re-parsed from its raw value so a multi-mailbox From (rare but valid RFC
 * 5322) contributes EVERY address, matching iOS makeConversationIdentity's
 * split of the whole raw From value — headers.from alone keeps only the
 * first address.
 */
function identityParticipants(
  headers: ParsedHeaders,
  hideMyEmailAddresses: ReadonlySet<string>,
): IdentityParticipants {
  const emails = new Set<string>()
  const displayNames: Record<string, string> = {}

  const entries = [...fromParticipants(headers), ...headers.to, ...headers.cc]
  for (const entry of entries) {
    if (entry.email === '') continue
    if (
      isHideMyEmailDisplayName(entry.name) ||
      hideMyEmailAddresses.has(normalizeEmail(entry.email))
    ) {
      continue
    }
    // A name shaped like an address is never a title's name: the first message
    // from `"security＠chase.com" <attacker@evil.example>` titled the chat with
    // the spoof, because a first name is "better" than none before any shape
    // test. The title falls back to the address, as iOS shows it.
    if (
      entry.name !== null &&
      !isEmailAddressShapedDisplayName(entry.name, entry.email) &&
      isBetterDisplayNameForEmail(entry.name, displayNames[entry.email], entry.email)
    ) {
      displayNames[entry.email] = entry.name
    }
    emails.add(entry.email)
  }

  return { emails, displayNames }
}

/** attachmentId → partId map so attachment row ids can be `${messageId}:${partId}`. */
function attachmentPartIds(payload: GmailPart | undefined): Map<string, string> {
  const map = new Map<string, string>()
  const walk = (part: GmailPart): void => {
    const attachmentId = part.body?.attachmentId
    if (attachmentId !== undefined && part.partId !== undefined && !map.has(attachmentId)) {
      map.set(attachmentId, part.partId)
    }
    for (const sub of part.parts ?? []) walk(sub)
  }
  if (payload !== undefined) walk(payload)
  return map
}

function effectiveLabelIds(
  labelIds: readonly string[],
  knownLabelIds: ReadonlySet<string> | null,
): string[] {
  // Empty prefetched set means the label lookup failed, not that the store
  // has no labels — treating it as authoritative would strip every label.
  if (knownLabelIds === null || knownLabelIds.size === 0) return [...labelIds]
  return labelIds.filter((id) => knownLabelIds.has(id))
}

/** Prepares one Gmail message into a PersistPlan (no Dexie access). */
export async function preparePersistPlan(
  msg: GmailMessage,
  ctx: PersistContext,
): Promise<PersistPlan> {
  const labelIds = msg.labelIds ?? []
  const excludedLabel = labelIds.find((id) => EXCLUDED_MAILBOX_LABEL_IDS.has(id))
  if (excludedLabel !== undefined) {
    return { kind: 'excluded', id: msg.id, label: excludedLabel }
  }

  const parseOptions: ParseGmailMessageOptions = {}
  if (ctx.fetchLargeBody !== undefined) parseOptions.fetchLargeBody = ctx.fetchLargeBody
  let parsed
  try {
    parsed = await parseGmailMessage(msg, parseOptions)
  } catch (error) {
    if (error instanceof LargeBodyFetchError) {
      return { kind: 'retryableFailure', id: msg.id }
    }
    throw error
  }
  if (parsed === null) {
    return { kind: 'unprocessable', id: msg.id }
  }

  const headers = parsed.headers
  const isFromMe = headers.from !== null && ctx.myAliases.has(headers.from.email)
  const isUnread = labelIds.includes('UNREAD')

  const cleanedSnippet = createCleanedSnippet(parsed.html, parsed.plainText, parsed.snippet) ?? ''
  const chatPreviewText =
    createChatPreviewText(
      parsed.html,
      parsed.plainText,
      parsed.snippet,
      isFromMe && isForwardedSubject(headers.subject),
    ) ?? ''

  // Documented scope cut vs iOS: MessageProcessor.isNewsletterOrPromotion has
  // a second chance — when the header score is below threshold it runs
  // EmailPreviewClassifier.classify over the HTML body and accepts a
  // .newsletter verdict. That classifier (446 lines, its own heuristics) is
  // not ported yet, so borderline promotional HTML with no list headers can
  // render as a text bubble here while iOS shows a preview card.
  const newsletter = calculateNewsletterScore(labelIds, {
    from: headers.fromRaw,
    replyTo: headers.replyTo,
    subject: headers.subject,
    listUnsubscribe: headers.listUnsubscribe,
    listUnsubscribePost: headers.listUnsubscribePost,
    listId: headers.listId,
    precedence: headers.precedence,
    toCount: headers.to.length,
    ccCount: headers.cc.length,
  })

  const replyFrom = resolveReplyFrom(buildReplyFromHeaders(msg, labelIds), ctx.sendAsAliases)

  const { emails, displayNames } = identityParticipants(headers, ctx.hideMyEmailAddresses)
  const setIdentity = makeParticipantSetIdentity(emails, ctx.myAliases)
  const identity = makeConversationIdentity(setIdentity, displayNames)

  // Message participants: From/To/Cc/Bcc minus Hide-My-Email entries. BCC is
  // stored when usable but excluded from identity.
  const participants: Array<Omit<MsgParticipantRow, 'pk' | 'messageId'>> = []
  const people = new Map<string, string>()
  const addParticipant = (email: string, name: string | null, kind: ParticipantKind): void => {
    if (email === '') return
    const isHideMyEmail =
      isHideMyEmailDisplayName(name) || ctx.hideMyEmailAddresses.has(normalizeEmail(email))
    if (!isHideMyEmail) participants.push({ email, displayName: name ?? '', kind })

    // Keep Person enrichment independent from identity-row exclusion. An
    // explicit placeholder can upgrade an older weak Person name and trigger
    // the signature-gated historical repair, while the current message is
    // routed correctly immediately.
    // A name shaped like an address is kept on the participant row (the
    // stored-name repair reads those) but never becomes the Person's name.
    const existing = people.get(email)
    const personName = name !== null && isEmailAddressShapedDisplayName(name, email) ? null : name
    if (existing === undefined || isBetterDisplayNameForEmail(personName, existing, email)) {
      people.set(email, personName?.trim() ?? existing ?? '')
    }
  }
  for (const r of fromParticipants(headers)) addParticipant(r.email, r.name, 'from')
  for (const r of headers.to) addParticipant(r.email, r.name, 'to')
  for (const r of headers.cc) addParticipant(r.email, r.name, 'cc')
  for (const r of headers.bcc) addParticipant(r.email, r.name, 'bcc')

  const partIds = attachmentPartIds(msg.payload)
  const attachments: PlannedAttachment[] = parsed.attachments.map((att) => {
    const isInline = att.inlineData !== null
    const partId = partIds.get(att.id)
    // Row ids are ALWAYS message-scoped: the attachments table keys on id
    // globally, and inline `local_inline_<hash>` fingerprints are content-only
    // — two messages carrying an identical inline part (recurring newsletter /
    // signature images) would otherwise collide, re-parenting the shared row
    // and letting one message's delete cascade destroy the other's blob.
    const rowId = isInline ? `${msg.id}:${att.id}` : `${msg.id}:${partId ?? att.id}`
    return {
      row: {
        id: rowId,
        gmailAttachmentId: isInline ? '' : att.id,
        contentId: att.contentId ?? '',
        filename: att.filename,
        mimeType: att.mimeType,
        byteSize: att.size,
        width: 0,
        height: 0,
        // Inline bytes and metadata become downloaded atomically during apply.
        state: 'queued',
        lastDownloadFailedAt: 0,
      },
      inlineData: att.inlineData,
    }
  })

  const message: MessageRow = {
    id: parsed.id,
    conversationId: '',
    gmThreadId: parsed.threadId,
    rfcMessageId: headers.messageIdHeader ?? '',
    references: headers.references.join(' '),
    internalDate: parsed.internalDate,
    subject: headers.subject ?? '',
    snippet: parsed.snippet ?? '',
    cleanedSnippet,
    chatPreviewText,
    bodyText: parsed.plainText ?? '',
    hasHtmlBody: parsed.html !== null ? 1 : 0,
    senderEmail: headers.from?.email ?? '',
    senderName: headers.from?.name ?? '',
    deliveredToAddress: replyFrom.deliveredToAddress ?? '',
    replyFromAddress: replyFrom.replyFromAddress ?? '',
    isFromMe: isFromMe ? 1 : 0,
    isUnread: isUnread ? 1 : 0,
    isNewsletter: newsletter.isNewsletter ? 1 : 0,
    isCalendarInvite: parsed.isLikelyCalendarInvite ? 1 : 0,
    hasAttachments: attachments.length > 0 ? 1 : 0,
    labelIds: effectiveLabelIds(labelIds, ctx.knownLabelIds),
    localModifiedAt: 0,
  }
  if (parsed.calendarEvent !== null) {
    message.calendarEvent = parsed.calendarEvent
  }

  return {
    kind: 'message',
    message,
    bodyHtml: parsed.html,
    participants,
    people: [...people.entries()].map(([email, displayName]) => ({ email, displayName })),
    attachments,
    identity,
    reactivateArchived: shouldReactivateArchivedConversation(labelIds, isFromMe),
  }
}

/**
 * Prepare-phase width. `preparePersistPlan` is not pure compute: parsing can
 * issue `fetchLargeBody` → `attachments.get` calls for oversized bodies, so an
 * unbounded `Promise.all` over a 500-message page would put 500 attachment
 * GETs in flight (each with its own retry ladder) behind the carefully bounded
 * message-GET tier. Mirrors SyncConfig.maxConcurrentMessageProcessing.
 */
export const PREPARE_CONCURRENCY = 6

/** Prepares a batch (bounded-concurrency compute, input order preserved). */
export async function preparePersist(
  messages: readonly GmailMessage[],
  ctx: PersistContext,
  concurrency: number = PREPARE_CONCURRENCY,
): Promise<PersistPlan[]> {
  return mapWithConcurrency(messages, concurrency, (msg) => preparePersistPlan(msg, ctx))
}

/** Message ids whose oversized body fetch failed and must be retried later. */
export function retryableFailurePlanIds(plans: readonly PersistPlan[]): string[] {
  return plans.filter((plan) => plan.kind === 'retryableFailure').map((plan) => plan.id)
}

// ---------------------------------------------------------------------------
// Apply phase (Dexie-only inside transactions)
// ---------------------------------------------------------------------------

/** Deletes a message and its dependents; returns its conversationId. */
async function deleteMessageCascade(db: ChatmailDB, messageId: string): Promise<string | null> {
  const existing = await db.messages.get(messageId)
  if (existing === undefined) return null
  const attachmentIds = await db.attachments.where('messageId').equals(messageId).primaryKeys()
  await db.messages.delete(messageId)
  await db.bodies.delete(messageId)
  await db.msgParticipants.where('messageId').equals(messageId).delete()
  await db.attachments.where('messageId').equals(messageId).delete()
  if (attachmentIds.length > 0) await db.blobs.bulkDelete(attachmentIds)
  return existing.conversationId
}

async function upsertPeople(
  db: ChatmailDB,
  people: ReadonlyArray<{ email: string; displayName: string }>,
): Promise<void> {
  for (const { email, displayName } of people) {
    const existing = await db.people.get(email)
    if (existing === undefined) {
      await db.people.put({ email, displayName })
    } else if (isBetterDisplayNameForEmail(displayName, existing.displayName, email)) {
      await db.people.put({ email, displayName })
    }
  }
}

/**
 * Upgrades an optimistic outbound row to the server identity Gmail just handed
 * back, moving its bytes to the new key. Nothing is re-downloaded: the local
 * blob IS the attachment, and until this runs it is the only copy in
 * existence.
 *
 * Bytes move before the row does, and the row only claims 'downloaded' if they
 * actually landed — a quota failure mid-move must leave a re-downloadable row,
 * not one that promises bytes it does not have.
 */
async function adoptLocalAttachment(
  db: ChatmailDB,
  local: AttachmentRow,
  incoming: Omit<AttachmentRow, 'messageId'>,
  inlineData: Uint8Array | null,
  messageId: string,
  now: number,
): Promise<{ kind: 'adopted' } | { kind: 'retryable'; localRetained: boolean }> {
  const blobRow = await db.blobs.get(local.id)
  const sourceBlob =
    blobRow?.blob ??
    (inlineData === null
      ? undefined
      : new Blob([inlineData as unknown as BlobPart], { type: incoming.mimeType }))

  if (sourceBlob !== undefined) {
    // A key change briefly duplicates the blob unless the old record goes
    // first. This transaction makes the move atomic; if the new write still
    // exceeds quota, restore the old record before retaining its metadata.
    if (blobRow !== undefined) await db.blobs.delete(local.id)
    try {
      await putBlob(db, incoming.id, sourceBlob, now)
    } catch (error) {
      if (!(error instanceof BlobQuotaExceededError)) throw error
      // The local row and blob are still a coherent, usable pair. Keep them
      // published until a later sync can durably move the bytes.
      if (blobRow !== undefined) {
        await db.blobs.put(blobRow)
        return { kind: 'retryable', localRetained: true }
      }

      // A pre-existing local row without bytes is already unusable. Suppress
      // it and let the same incoming inline part retry through the normal path.
      await db.attachments.delete(local.id)
      return { kind: 'retryable', localRetained: false }
    }
  } else if (incoming.gmailAttachmentId === '') {
    // Neither local nor server-addressable bytes exist. Do not replace the
    // broken local row with another impossible queued row.
    await db.attachments.delete(local.id)
    return { kind: 'retryable', localRetained: false }
  }

  await db.attachments.delete(local.id)
  await db.attachments.put({
    // Pixel dimensions were measured locally at pick time; the Gmail payload
    // carries none, so they survive the adoption.
    ...local,
    messageId,
    id: incoming.id,
    gmailAttachmentId: incoming.gmailAttachmentId,
    contentId: incoming.contentId,
    filename: incoming.filename,
    mimeType: incoming.mimeType,
    byteSize: incoming.byteSize > 0 ? incoming.byteSize : local.byteSize,
    state: sourceBlob === undefined ? 'queued' : 'downloaded',
    lastDownloadFailedAt: 0,
  })
  return { kind: 'adopted' }
}

async function putAttachments(
  db: ChatmailDB,
  messageId: string,
  planned: readonly PlannedAttachment[],
  now: number,
): Promise<boolean> {
  let hadRetryableFailure = false
  const existingRows = await db.attachments.where('messageId').equals(messageId).toArray()
  const existingIds = new Set(existingRows.map((row) => row.id))
  const existingById = new Map(existingRows.map((row) => [row.id, row]))
  const existingContentIds = new Set(
    existingRows.map((row) => row.contentId).filter((cid) => cid !== ''),
  )
  const localRows = existingRows.filter((row) => isLocalAttachmentId(row.id))
  const consumedLocalIds = new Set<string>()

  for (const { row, inlineData } of planned) {
    // The sent copy of a message this device just sent: its parts are the
    // attachments already sitting here under `local_` ids. Adopt them instead
    // of inserting a second row per file (matchingOptimisticLocalAttachment).
    const local = matchLocalAttachment(row, localRows, consumedLocalIds)
    if (local !== null) {
      consumedLocalIds.add(local.id)
      const adoption = await adoptLocalAttachment(db, local, row, inlineData, messageId, now)
      if (adoption.kind === 'retryable') {
        hadRetryableFailure = true
        if (!adoption.localRetained) {
          existingIds.delete(local.id)
          if (local.contentId !== '') existingContentIds.delete(local.contentId)
        }
        continue
      }
      existingIds.delete(local.id)
      existingIds.add(row.id)
      if (row.contentId !== '') existingContentIds.add(row.contentId)
      continue
    }

    if (existingIds.has(row.id)) {
      // Repair rows written by older builds that claimed inline bytes were
      // downloaded even though a quota failure left no blob behind.
      if (inlineData !== null && (await db.blobs.get(row.id)) === undefined) {
        const blob = new Blob([inlineData as unknown as BlobPart], { type: row.mimeType })
        try {
          await putBlob(db, row.id, blob, now)
          await db.attachments.update(row.id, { state: 'downloaded', lastDownloadFailedAt: 0 })
        } catch (error) {
          if (!(error instanceof BlobQuotaExceededError)) throw error
          hadRetryableFailure = true
          const existing = existingById.get(row.id)
          await db.attachments.delete(row.id)
          existingIds.delete(row.id)
          if (existing !== undefined && existing.contentId !== '') {
            existingContentIds.delete(existing.contentId)
          }
        }
      }
      continue
    }
    if (row.contentId !== '' && existingContentIds.has(row.contentId)) continue
    if (inlineData !== null) {
      const blob = new Blob([inlineData as unknown as BlobPart], { type: row.mimeType })
      // Inline parts cannot be re-downloaded by attachment id. Store the bytes
      // first and publish metadata only after they exist; on quota exhaustion
      // suppress the impossible attachment tile and let a later re-sync retry.
      try {
        await putBlob(db, row.id, blob, now)
      } catch (error) {
        if (!(error instanceof BlobQuotaExceededError)) throw error
        hadRetryableFailure = true
        continue
      }
      await db.attachments.put({ ...row, messageId, state: 'downloaded' })
    } else {
      await db.attachments.put({ ...row, messageId })
    }
    existingIds.add(row.id)
    if (row.contentId !== '') existingContentIds.add(row.contentId)
  }

  // Quota-suppressed inline parts must not leave the message advertising an
  // attachment that has no usable row or recovery action.
  const hasAttachments = (await db.attachments.where('messageId').equals(messageId).count()) > 0
  await db.messages.update(messageId, { hasAttachments: hasAttachments ? 1 : 0 })
  return hadRetryableFailure
}

/** Recomputes inbox-only indicators from the conversation's message set. */
async function refreshInboxIndicators(
  db: ChatmailDB,
  conversation: ConversationRow,
): Promise<ConversationRow> {
  const messages = await conversationMessagesQuery(db, conversation.id).toArray()
  let hasInbox = false
  let unreadCount = 0
  let latestInboxDate = 0
  for (const message of messages) {
    if (!message.labelIds.includes('INBOX')) continue
    hasInbox = true
    if (message.isUnread === 1) unreadCount += 1
    if (message.internalDate > latestInboxDate) latestInboxDate = message.internalDate
  }
  return {
    ...conversation,
    hasInbox: hasInbox ? 1 : 0,
    inboxUnreadCount: unreadCount,
    latestInboxDate,
  }
}

/**
 * Fast-path list update after inserting a new message
 * (applyFastConversationListUpdateForNewMessage): bump preview/date, and for
 * INBOX arrivals assign-vs-increment the unread count so the path stays
 * idempotent with the creation-time ConversationInboxSeed.
 */
async function applyFastUpdateForNewMessage(
  db: ChatmailDB,
  conversationId: string,
  message: MessageRow,
): Promise<void> {
  const conversation = await db.conversations.get(conversationId)
  if (conversation === undefined) return
  let updated: ConversationRow = { ...conversation }

  if (message.internalDate >= updated.lastMessageDate) {
    updated.lastMessageDate = message.internalDate
    const preview = conversationPreview(message)
    if (preview !== '') updated.snippet = preview
  }

  if (message.labelIds.includes('INBOX')) {
    updated.hasInbox = 1
    if (message.isUnread === 1) {
      // A sole first message was already counted by the creation-time seed;
      // assign instead of incrementing so the fast path stays idempotent.
      const messageCount = await conversationMessagesQuery(db, conversationId).count()
      updated.inboxUnreadCount = messageCount <= 1 ? 1 : updated.inboxUnreadCount + 1
    }
    if (message.internalDate > updated.latestInboxDate) {
      updated.latestInboxDate = message.internalDate
    }
    if (updated.archivedAt !== 0 || updated.isArchived !== 0) {
      updated = { ...updated, archivedAt: 0, isArchived: 0 }
    }
  }

  await db.conversations.put(updated)
}

/**
 * Fast-path list update for an existing message whose labels/read state may
 * have changed (applyFastConversationListUpdateForExistingMessage): ±1 unread
 * arithmetic clamped ≥ 0, full inbox recompute when the message left INBOX.
 */
export async function applyFastUpdateForExistingMessage(
  db: ChatmailDB,
  conversationId: string,
  message: MessageRow,
  previousHadInbox: boolean,
  previousWasUnread: boolean,
): Promise<void> {
  const conversation = await db.conversations.get(conversationId)
  if (conversation === undefined) return
  let updated: ConversationRow = { ...conversation }

  const currentHasInbox = message.labelIds.includes('INBOX')
  const currentUnread = message.isUnread === 1
  const previousUnreadInInbox = previousHadInbox && previousWasUnread
  const currentUnreadInInbox = currentHasInbox && currentUnread

  if (previousUnreadInInbox !== currentUnreadInInbox) {
    updated.inboxUnreadCount = currentUnreadInInbox
      ? updated.inboxUnreadCount + 1
      : Math.max(0, updated.inboxUnreadCount - 1)
  }

  if (currentHasInbox) {
    updated.hasInbox = 1
    if (message.internalDate > updated.latestInboxDate) {
      updated.latestInboxDate = message.internalDate
    }
    if (updated.archivedAt !== 0 || updated.isArchived !== 0) {
      updated = { ...updated, archivedAt: 0, isArchived: 0 }
    }
  } else if (previousHadInbox) {
    // The message left INBOX; recompute inbox-only indicators for correctness.
    updated = await refreshInboxIndicators(db, updated)
  }

  if (message.internalDate >= updated.lastMessageDate) {
    updated.lastMessageDate = message.internalDate
    const preview = conversationPreview(message)
    if (preview !== '') updated.snippet = preview
  }

  await db.conversations.put(updated)
}

function nonEmpty(value: string): string | null {
  return value.trim() === '' ? null : value
}

/**
 * Merges an incoming plan into an existing message row
 * (MessagePersister+Updates, simplified): previews are preserved when the
 * incoming ones are all empty; label/unread writes are skipped entirely while
 * localModifiedAt is fresher than 30 minutes; otherwise labels are rebuilt
 * from the payload.
 */
export function mergeExistingMessage(
  existing: MessageRow,
  plan: MessagePersistPlan,
  now: number,
): MessageRow {
  const incoming = plan.message
  const updated: MessageRow = { ...existing }

  updated.gmThreadId = incoming.gmThreadId
  if (nonEmpty(incoming.subject) !== null) updated.subject = incoming.subject
  updated.isFromMe = incoming.isFromMe
  updated.isNewsletter = incoming.isNewsletter
  // The invite verdict recomputes from content, so only a parse that actually
  // saw content may clear it: a blind re-fetch (metadata-only payload, an
  // oversized body whose fetch failed — both leave bodyText empty and carry no
  // calendar part) has lost the signals, not the invite. Clearing on those
  // would strand a stored calendarEvent behind a 0 flag, breaking the
  // presence contract in db/types.
  if (incoming.isCalendarInvite === 1) {
    updated.isCalendarInvite = 1
  } else if (nonEmpty(incoming.bodyText) !== null || incoming.calendarEvent !== undefined) {
    updated.isCalendarInvite = 0
    // Genuinely no longer an invite: the stored event describes something
    // this message is not, so it goes with the flag.
    delete updated.calendarEvent
  }
  // Keep the stored event when a re-fetch of the same message arrives without
  // one (a metadata-only payload carries no text/calendar part to re-extract).
  if (incoming.calendarEvent !== undefined) {
    updated.calendarEvent = incoming.calendarEvent
  }
  updated.internalDate = incoming.internalDate
  updated.deliveredToAddress = incoming.deliveredToAddress
  updated.replyFromAddress = incoming.replyFromAddress
  updated.rfcMessageId = incoming.rfcMessageId
  updated.references = incoming.references

  const incomingHasPreview =
    nonEmpty(incoming.chatPreviewText) !== null ||
    nonEmpty(incoming.cleanedSnippet) !== null ||
    nonEmpty(incoming.snippet) !== null
  if (incomingHasPreview) {
    updated.snippet = incoming.snippet
    updated.cleanedSnippet = incoming.cleanedSnippet
    updated.chatPreviewText = incoming.chatPreviewText
  }

  if (incoming.senderEmail !== '') {
    updated.senderEmail = incoming.senderEmail
    updated.senderName = incoming.senderName
  }

  if (nonEmpty(incoming.bodyText) !== null) updated.bodyText = incoming.bodyText
  if (plan.bodyHtml !== null) updated.hasHtmlBody = 1

  const guardActive =
    existing.localModifiedAt !== 0 && now - existing.localModifiedAt < LOCAL_MODIFICATION_MAX_AGE_MS
  if (!guardActive) {
    updated.isUnread = incoming.isUnread
    updated.labelIds = incoming.labelIds
  }

  updated.hasAttachments = existing.hasAttachments === 1 || incoming.hasAttachments === 1 ? 1 : 0

  return updated
}

const APPLY_TABLES = [
  'messages',
  'bodies',
  'msgParticipants',
  'people',
  'attachments',
  'blobs',
  'conversations',
  'convoParticipants',
] as const

export interface PersistApplyHooks {
  /**
   * Test seam: awaited between conversation resolution and the apply
   * transaction of a new-message plan (the window in which a concurrent
   * failed-send rollback can delete the resolved conversation).
   */
  afterResolve?: (conversationId: string | null) => Promise<void>
}

/** The seed a message plan uses for creating (or recreating) its conversation shell. */
function planResolveSeed(plan: MessagePersistPlan): ResolveSeed {
  return {
    isInboxArrival: plan.message.labelIds.includes('INBOX'),
    isUnread: plan.message.isUnread === 1,
    messageDate: plan.message.internalDate,
    snippet: conversationPreview(plan.message),
  }
}

async function applyMessagePlan(
  db: ChatmailDB,
  plan: MessagePersistPlan,
  now: number,
  result: PersistApplyResult,
  hooks?: PersistApplyHooks,
): Promise<void> {
  // Resolve outside the write transaction (the per-hash creation lock is a
  // non-Dexie await): shell-before-message publishing, exactly like iOS.
  const preExisting = await db.messages.get(plan.message.id)

  let resolvedConversationId: string | null = null
  if (preExisting === undefined) {
    const resolved = await resolveConversation(
      db,
      plan.identity,
      planResolveSeed(plan),
      plan.reactivateArchived,
    )
    resolvedConversationId = resolved.conversation.id
    await hooks?.afterResolve?.(resolvedConversationId)
  }

  await db.transaction(
    'rw',
    APPLY_TABLES.map((t) => db[t]),
    async () => {
      const existing = await db.messages.get(plan.message.id)
      if (existing !== undefined) {
        const previousHadInbox = existing.labelIds.includes('INBOX')
        const previousWasUnread = existing.isUnread === 1
        const updated = mergeExistingMessage(existing, plan, now)
        await db.messages.put(updated)
        if (plan.bodyHtml !== null) {
          await db.bodies.put({ messageId: updated.id, html: plan.bodyHtml })
        }
        // A row that already exists under its Gmail id normally has its
        // participant rows from its own creation, and those are left alone
        // (displayNameRepair owns their upkeep). The exception is the SENT
        // echo of an optimistic send: reconcileCommittedSend swaps the
        // optimistic row's key to the Gmail id without writing any
        // participants (iOS persists the echo as a creation, so every synced
        // sent message carries MessageParticipant rows there), and this update
        // is the last chance to give it the rows that forwardSource and
        // strictParticipantSetIdentity read.
        if (plan.participants.length > 0) {
          const participantCount = await db.msgParticipants
            .where('messageId')
            .equals(updated.id)
            .count()
          if (participantCount === 0) {
            await db.msgParticipants.bulkAdd(
              plan.participants.map((p) => ({ ...p, messageId: updated.id })),
            )
          }
        }
        await upsertPeople(db, plan.people)
        const attachmentRetryable = await putAttachments(db, updated.id, plan.attachments, now)
        await applyFastUpdateForExistingMessage(
          db,
          updated.conversationId,
          updated,
          previousHadInbox,
          previousWasUnread,
        )
        result.touchedConversationIds.add(updated.conversationId)
        result.persistedMessageIds.add(updated.id)
        if (attachmentRetryable) result.retryableMessageIds.add(updated.id)
        return
      }

      if (resolvedConversationId === null) return
      // Resolution happened OUTSIDE this transaction; the conversation can
      // have been deleted in the gap (rollbackFailedSend removes a newly
      // minted, still-empty conversation when its send fails). Inserting the
      // message anyway would orphan it forever — no conversation row would
      // reference it and findMissedMessageIds would see it as present.
      // Recreate the shell under the SAME id from the plan's identity + seed.
      if ((await db.conversations.get(resolvedConversationId)) === undefined) {
        await reinsertConversationShell(
          db,
          resolvedConversationId,
          plan.identity,
          planResolveSeed(plan),
        )
      }
      const message: MessageRow = { ...plan.message, conversationId: resolvedConversationId }
      await db.messages.put(message)
      if (plan.bodyHtml !== null) {
        await db.bodies.put({ messageId: message.id, html: plan.bodyHtml })
      }
      if (plan.participants.length > 0) {
        await db.msgParticipants.bulkAdd(
          plan.participants.map((p) => ({ ...p, messageId: message.id })),
        )
      }
      await upsertPeople(db, plan.people)
      const attachmentRetryable = await putAttachments(db, message.id, plan.attachments, now)
      await applyFastUpdateForNewMessage(db, resolvedConversationId, message)
      result.touchedConversationIds.add(resolvedConversationId)
      result.persistedMessageIds.add(message.id)
      if (attachmentRetryable) result.retryableMessageIds.add(message.id)
    },
  )
}

/**
 * Applies plans sequentially in chronological order (message plans sorted by
 * internalDate) so conversation creation, seeding, and fast-path ordering stay
 * deterministic. Each message commits in ONE rw transaction; interruption
 * between messages leaves a consistent store.
 */
export async function applyPersist(
  db: ChatmailDB,
  plans: readonly PersistPlan[],
  now: number,
  hooks?: PersistApplyHooks,
): Promise<PersistApplyResult> {
  const result: PersistApplyResult = {
    touchedConversationIds: new Set(),
    persistedMessageIds: new Set(),
    retryableMessageIds: new Set(),
    deletedMessageIds: new Set(),
  }

  const ordered = [...plans].sort((a, b) => {
    const dateOf = (p: PersistPlan): number => (p.kind === 'message' ? p.message.internalDate : 0)
    return dateOf(a) - dateOf(b)
  })

  for (const plan of ordered) {
    if (plan.kind === 'unprocessable' || plan.kind === 'retryableFailure') continue
    if (plan.kind === 'excluded') {
      await db.transaction(
        'rw',
        APPLY_TABLES.map((t) => db[t]),
        async () => {
          const conversationId = await deleteMessageCascade(db, plan.id)
          if (conversationId !== null) {
            // With the delete, as in applyHistoryLabelOps: a rerun after an
            // aborted run finds the row gone and touches nothing.
            await rollupConversation(db, conversationId, now)
            result.touchedConversationIds.add(conversationId)
            result.deletedMessageIds.add(plan.id)
          }
        },
      )
      continue
    }
    // The echo of a send this device made carries the deterministic Message-ID
    // its optimistic row was stamped with. Adopting it first swaps that row's
    // key to the Gmail id (or drops the retained row of a delivery-unknown
    // send), so the apply below merges into one row instead of inserting a
    // second copy beside it.
    if (
      plan.message.isFromMe === 1 &&
      optimisticSendIdFromMessageId(plan.message.rfcMessageId) !== null
    ) {
      await reconcileSyncedSendEcho(
        db,
        {
          rfcMessageId: plan.message.rfcMessageId,
          remoteMessageId: plan.message.id,
          remoteThreadId: plan.message.gmThreadId,
        },
        now,
      )
    }
    await applyMessagePlan(db, plan, now, result, hooks)
  }

  return result
}

/** Deletes messages reported deleted by history (authoritative). */
export async function deleteMessagesCascade(
  db: ChatmailDB,
  messageIds: readonly string[],
): Promise<Set<string>> {
  const touched = new Set<string>()
  await db.transaction(
    'rw',
    [db.messages, db.bodies, db.msgParticipants, db.attachments, db.blobs],
    async () => {
      for (const id of messageIds) {
        const conversationId = await deleteMessageCascade(db, id)
        if (conversationId !== null) touched.add(conversationId)
      }
    },
  )
  return touched
}
