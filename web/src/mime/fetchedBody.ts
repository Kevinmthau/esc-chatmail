// The text of a body part fetched by attachmentId. Port of
// TransferEncodingDecoder.fetchedBodyText and BodyCharsetDecoder.decode.
//
// Those bytes are the sender's own (attachments.get returns them as they are),
// so they are read by the charset the part's Content-Type declares: read as
// UTF-8, a windows-1252 or Shift_JIS body lost every non-ASCII character to
// U+FFFD (architecture review 2026-11, gap-mime-decoding-i18n#1). An inline
// body.data is never read here: Gmail serves inline text parts as UTF-8
// whatever their label.
//
// Labels are read as the WHATWG Encoding Standard reads them (TextDecoder),
// and iOS folds the same families (WHATWGCharset): the Shift_JIS labels are
// Windows-31J, gb2312 is GB18030's superset, euc-kr is UHC, big5 is
// Big5-HKSCS, iso-2022-jp reads the NEC row 13 characters, and the Latin-1
// and ASCII labels are windows-1252; cp932, which WHATWG does not name and
// CoreFoundation reads, is mapped to shift_jis (charsetLabel.ts). Node's ICU
// and browsers still differ on some big5 and euc-kr bytes, which is why the
// shared cases leave those two to iOS. iso-2022-kr differs too: WHATWG maps it
// to its "replacement" decoder, so web reads those bytes as UTF-8 (they are
// 7-bit) where iOS decodes them.

import type { GmailHeader } from '../gmail/types'
import { whatwgLabel } from './charsetLabel'
import {
  contentTransferEncoding,
  decodeDamages,
  decodeQuotedPrintableBytes,
  isProvablyDecoded,
} from './decode'

const lossyUtf8 = new TextDecoder('utf-8')

/**
 * The charset parameter of the part's Content-Type, lowercased, or undefined.
 * The label ends at the first space or `(`, so a comment after it (RFC 2045's
 * `charset=us-ascii (Plain text)`) is not part of it, as
 * `TransferEncodingDecoder.charset` reads it.
 */
export function charsetOf(headers: readonly GmailHeader[] | undefined): string | undefined {
  const contentType = headers?.find((h) => h.name.toLowerCase() === 'content-type')?.value
  if (contentType === undefined) return undefined
  for (const parameter of contentType.split(';').slice(1)) {
    const equals = parameter.indexOf('=')
    if (equals === -1) continue
    if (parameter.slice(0, equals).trim().toLowerCase() !== 'charset') continue
    const trimmed = parameter.slice(equals + 1).trim()
    const cut = trimmed.search(/[ \t(]/)
    const value = (cut === -1 ? trimmed : trimmed.slice(0, cut))
      .replace(/^["']+|["']+$/g, '')
      .toLowerCase()
    return value.length === 0 ? undefined : value
  }
  return undefined
}

function strictDecode(bytes: Uint8Array, label: string): string | null {
  try {
    return new TextDecoder(label, { fatal: true }).decode(bytes)
  } catch {
    return null
  }
}

/**
 * Reads fetched bytes by their label, never failing and never guessing a
 * charset the part does not name: ISO-2022 bytes (7-bit, holding ESC) by
 * their label; then strict UTF-8, whatever the label says; then the label's
 * encoding; then UTF-8 with U+FFFD, as every body was read before.
 */
export function decodeBodyCharset(bytes: Uint8Array, charsetLabel: string | undefined): string {
  const label = charsetLabel === undefined ? undefined : whatwgLabel(charsetLabel.toLowerCase())
  if (
    label?.startsWith('iso-2022') === true &&
    bytes.every((byte) => byte < 0x80) &&
    bytes.includes(0x1b)
  ) {
    const decoded = strictDecode(bytes, label)
    if (decoded !== null) return decoded
  }
  const utf8 = strictDecode(bytes, 'utf-8')
  if (utf8 !== null) return utf8
  if (label !== undefined) {
    const decoded = strictDecode(bytes, label)
    if (decoded !== null) return decoded
  }
  return lossyUtf8.decode(bytes)
}

const UTF8_LABELS = new Set([
  'unicode-1-1-utf-8',
  'unicode11utf8',
  'unicode20utf8',
  'utf-8',
  'utf8',
  'x-unicode20utf8',
])

/**
 * Quoted-printable decoded on the bytes where the header names it, unless they
 * prove they were decoded already or the decode would damage them (a gained
 * C0 control, or invalid UTF-8 where the part is UTF-8), then read by the
 * part's charset.
 */
export function fetchedBodyText(
  bytes: Uint8Array,
  headers: readonly GmailHeader[] | undefined,
): string {
  const label = charsetOf(headers)
  let decoded = bytes
  if (
    contentTransferEncoding(headers)?.includes('quoted-printable') === true &&
    !isProvablyDecoded(bytes)
  ) {
    const output = decodeQuotedPrintableBytes(bytes)
    const requiresUtf8 = label === undefined || UTF8_LABELS.has(label)
    if (!decodeDamages(bytes, output, requiresUtf8)) decoded = output
  }
  return decodeBodyCharset(decoded, label)
}
