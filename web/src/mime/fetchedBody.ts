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
// Known deviation, as in the golden corpus's RFC 2047 cases: TextDecoder reads
// an iso-8859-1 label as windows-1252 (the WHATWG Encoding Standard), where
// iOS reads true Latin-1. They differ only on bytes 0x80-0x9F.

import type { GmailHeader } from '../gmail/types'
import { contentTransferEncoding, decodeQuotedPrintableBytes, isProvablyDecoded } from './decode'

const lossyUtf8 = new TextDecoder('utf-8')

/** The charset parameter of the part's Content-Type, lowercased, or undefined. */
export function charsetOf(headers: readonly GmailHeader[] | undefined): string | undefined {
  const contentType = headers?.find((h) => h.name.toLowerCase() === 'content-type')?.value
  if (contentType === undefined) return undefined
  for (const parameter of contentType.split(';').slice(1)) {
    const equals = parameter.indexOf('=')
    if (equals === -1) continue
    if (parameter.slice(0, equals).trim().toLowerCase() !== 'charset') continue
    const value = parameter
      .slice(equals + 1)
      .trim()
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
  const label = charsetLabel?.toLowerCase()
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

/**
 * Quoted-printable decoded on the bytes where the header names it and the
 * bytes do not prove they were decoded already, then read by the part's
 * charset.
 */
export function fetchedBodyText(
  bytes: Uint8Array,
  headers: readonly GmailHeader[] | undefined,
): string {
  const decoded =
    contentTransferEncoding(headers)?.includes('quoted-printable') === true &&
    !isProvablyDecoded(bytes)
      ? decodeQuotedPrintableBytes(bytes)
      : bytes
  return decodeBodyCharset(decoded, charsetOf(headers))
}
