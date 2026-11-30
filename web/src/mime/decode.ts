// Body/content decoding: Gmail base64url, quoted-printable (only where a
// part's header names it), and HTML entity decoding.
// Ports: TransferEncodingDecoder (gmailBodyBytes, decodingQuotedPrintableIfNamed,
// isProvablyDecoded), QuotedPrintableDecoder, HTMLEntityDecoder.

import type { GmailHeader } from '../gmail/types'

const utf8Decoder = new TextDecoder('utf-8')
const utf8Encoder = new TextEncoder()

/**
 * Decodes Gmail's URL-safe base64 (RFC 4648) permissively: `-`/`_` mapped to
 * `+`/`/`, incidental whitespace stripped, padding restored. Returns null when
 * the payload is not decodable.
 */
export function base64UrlDecodeToBytes(data: string): Uint8Array | null {
  let base64 = data
    .replace(/-/g, '+')
    .replace(/_/g, '/')
    .replace(/[\r\n\t ]/g, '')

  const remainder = base64.length % 4
  if (remainder > 0) {
    base64 += '='.repeat(4 - remainder)
  }

  let binary: string
  try {
    binary = atob(base64)
  } catch {
    return null
  }

  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i)
  }
  return bytes
}

/** base64url → UTF-8 string (lossy replacement on invalid sequences). */
export function base64UrlDecodeToString(data: string): string | null {
  const bytes = base64UrlDecodeToBytes(data)
  if (bytes === null) return null
  return utf8Decoder.decode(bytes)
}

/** Standard (non-URL-safe) base64 decoded as UTF-8 text: `base64DecodeBytes` read as UTF-8. */
export function base64DecodeText(text: string): string | null {
  const bytes = base64DecodeBytes(text)
  return bytes === null ? null : utf8Decoder.decode(bytes)
}

/**
 * Standard (non-URL-safe) base64 as bytes, for a raw-source inner part, which
 * reads them by its charset (port of `TransferEncodingDecoder.base64Bytes`):
 * whitespace removed and padding restored, any other unknown character refused.
 */
export function base64DecodeBytes(text: string): Uint8Array | null {
  const compact = text.replace(/[\n\t ]/g, '')
  if (compact.length === 0) return null

  const remainder = compact.length % 4
  const padded = remainder === 0 ? compact : compact + '='.repeat(4 - remainder)

  let binary: string
  try {
    binary = atob(padded)
  } catch {
    return null
  }
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i)
  }
  return bytes
}

/** The value of one ASCII hex digit byte, or null for any other byte. */
export function hexValue(byte: number): number | null {
  if (byte >= 48 && byte <= 57) return byte - 48 // 0-9
  if (byte >= 65 && byte <= 70) return byte - 55 // A-F
  if (byte >= 97 && byte <= 102) return byte - 87 // a-f
  return null
}

/** Minimal quoted-printable decoder: soft line breaks and =XX hex escapes. */
export function decodeQuotedPrintableToBytes(text: string): Uint8Array {
  return decodeQuotedPrintableBytes(utf8Encoder.encode(text))
}

/** The same decode on bytes (port of `QuotedPrintableDecoder.decodeToData(_: [UInt8])`). */
export function decodeQuotedPrintableBytes(bytes: Uint8Array): Uint8Array {
  const output: number[] = []

  let i = 0
  while (i < bytes.length) {
    const byte = bytes[i]!
    if (byte === 61) {
      // '='
      // Soft line break: "=\r\n" or "=\n"
      if (i + 1 < bytes.length) {
        const next = bytes[i + 1]!
        if (next === 10) {
          i += 2
          continue
        }
        if (next === 13) {
          if (i + 2 < bytes.length && bytes[i + 2] === 10) {
            i += 3
            continue
          }
        }
      }

      // Hex escape: =XX
      if (i + 2 < bytes.length) {
        const hi = hexValue(bytes[i + 1]!)
        const lo = hexValue(bytes[i + 2]!)
        if (hi !== null && lo !== null) {
          output.push(hi * 16 + lo)
          i += 3
          continue
        }
      }

      // Fallback: keep literal '='
      output.push(byte)
      i += 1
    } else {
      output.push(byte)
      i += 1
    }
  }

  return new Uint8Array(output)
}

export function decodeQuotedPrintable(text: string): string {
  return utf8Decoder.decode(decodeQuotedPrintableToBytes(text))
}

/** The longest line quoted-printable may write, not counting its line break (RFC 2045 §6.7). */
export const MAXIMUM_ENCODED_LINE_LENGTH = 76

/**
 * Whether the bytes hold something quoted-printable cannot have written (RFC
 * 2045 §6.7): an `=` followed by neither two hex digits (either case) nor a
 * line break; a byte above 0x7F; or a line longer than 76 characters, not
 * counting its line break (a carriage return is never counted, and a line feed
 * ends the line). An `=` at the very end is a soft break with its line break
 * lost, not proof. Port of `TransferEncodingDecoder.isProvablyDecoded`.
 */
export function isProvablyDecoded(bytes: Uint8Array): boolean {
  let lineLength = 0
  for (let index = 0; index < bytes.length; index += 1) {
    const byte = bytes[index]!
    if (byte >= 0x80) return true
    if (byte === 10) {
      lineLength = 0
      continue
    }
    if (byte === 13) continue
    lineLength += 1
    if (lineLength > MAXIMUM_ENCODED_LINE_LENGTH) return true
    if (byte !== 61) continue
    const next = index + 1
    if (next >= bytes.length || bytes[next] === 10 || bytes[next] === 13) continue
    if (
      next + 1 >= bytes.length ||
      hexValue(bytes[next]!) === null ||
      hexValue(bytes[next + 1]!) === null
    ) {
      return true
    }
  }
  return false
}

/**
 * The charset parameter of the part's Content-Type, lowercased, or undefined.
 * The label ends at the first space or `(`, so a comment after it (RFC 2045's
 * `charset=us-ascii (Plain text)`) is not part of it, as
 * `TransferEncodingDecoder.charset` reads it. The first `charset=` wins even
 * when it is empty.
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

/** Whether `label` names an ISO-2022 encoding, whose text is written in ESC, SO and SI. */
export function isIso2022Label(label: string | undefined): boolean {
  return label?.toLowerCase().startsWith('iso-2022') === true
}

/** The part's Content-Transfer-Encoding, lowercased, or undefined. */
export function contentTransferEncoding(
  headers: readonly GmailHeader[] | undefined,
): string | undefined {
  return headers
    ?.find((h) => h.name.toLowerCase() === 'content-transfer-encoding')
    ?.value.toLowerCase()
}

/**
 * Applies Content-Transfer-Encoding to an already base64-decoded body string
 * (port of `TransferEncodingDecoder.decodingQuotedPrintableIfNamed`).
 * Quoted-printable is decoded only where the header names it: a part with no
 * such header is 7bit (RFC 2045 §6.1), and the guess this replaced turned a
 * reset link's `?id=12345` into `?id`, U+0012, `345`. Even then the text is
 * kept as it is where it proves it was decoded already, or where its decode
 * would gain a C0 control or invalid UTF-8 (`decodeDamages`), which is what a
 * second decode makes. Still open until a `format=full` capture settles
 * Gmail's contract, and not small: QP-labelled text that is all ASCII, has
 * every line within 76 characters and no `=` but valid hex, and whose `=XX`
 * runs decode to printable ASCII, tab, LF or CR, is decoded a second time
 * (`?id=23456` into `?id#456`).
 */
export function decodeTransferEncoding(
  text: string,
  headers: readonly GmailHeader[] | undefined,
): string {
  if (contentTransferEncoding(headers)?.includes('quoted-printable') !== true) return text
  const input = utf8Encoder.encode(text)
  if (isProvablyDecoded(input)) return text
  const output = decodeQuotedPrintableBytes(input)
  if (decodeDamages(input, output, true, isIso2022Label(charsetOf(headers)))) return text
  return utf8Decoder.decode(output)
}

const strictUtf8Decoder = new TextDecoder('utf-8', { fatal: true })

function controlCount(bytes: Uint8Array, allowsIso2022Controls: boolean): number {
  let count = 0
  for (const byte of bytes) {
    if (byte >= 0x20 || byte === 0x09 || byte === 0x0a || byte === 0x0d) continue
    if (allowsIso2022Controls && (byte === 0x1b || byte === 0x0e || byte === 0x0f)) continue
    count += 1
  }
  return count
}

/**
 * Whether a decode of `input` to `output` gained a C0 control other than tab,
 * line feed and carriage return, or, where `requiresUtf8`, left bytes that are
 * not valid UTF-8 (port of `TransferEncodingDecoder.decodeDamages`). Where
 * `allowsIso2022Controls`, ESC, SO and SI are no damage: ISO-2022 text is
 * written in them.
 */
export function decodeDamages(
  input: Uint8Array,
  output: Uint8Array,
  requiresUtf8: boolean,
  allowsIso2022Controls = false,
): boolean {
  if (controlCount(output, allowsIso2022Controls) > controlCount(input, allowsIso2022Controls)) {
    return true
  }
  if (!requiresUtf8) return false
  try {
    strictUtf8Decoder.decode(output)
    return false
  } catch {
    return true
  }
}

// MARK: - HTML entity decoding
//
// Single-pass scanner over the limited entity set the iOS pipeline handles
// (HTMLEntityDecoder / TextProcessing.decodeHTMLEntities).

const NAMED_ENTITY_MAP: Record<string, string> = {
  nbsp: ' ',
  amp: '&',
  lt: '<',
  gt: '>',
  quot: '"',
  apos: "'",
  zwnj: '',
  zwj: '',
  ldquo: '"',
  rdquo: '"',
  lsquo: "'",
  rsquo: "'",
  ndash: '–',
  mdash: '—',
  hellip: '…',
}

const NUMERIC_ENTITY_MAP: Record<string, string> = {
  '160': ' ',
  '39': "'",
  '34': '"',
  '8204': '',
  '8205': '',
  '8220': '"',
  '8221': '"',
  '8216': "'",
  '8217': "'",
  '8211': '–',
  '8212': '—',
  '8230': '…',
}

const HEX_ENTITY_MAP: Record<string, string> = {
  a0: ' ',
  '00a0': ' ',
  '200c': '',
  '200d': '',
}

/**
 * Decodes the pipeline's known HTML entities and strips zero-width characters.
 */
export function decodeHtmlEntities(text: string): string {
  let result = ''
  if (text.includes('&')) {
    let index = 0
    while (index < text.length) {
      if (text[index] === '&') {
        const semicolonIndex = text.indexOf(';', index + 1)
        if (semicolonIndex > index + 1 && semicolonIndex - index <= 12) {
          const entity = text.slice(index + 1, semicolonIndex)
          let replacement: string | undefined
          if (entity.startsWith('#x') || entity.startsWith('#X')) {
            replacement = HEX_ENTITY_MAP[entity.slice(2).toLowerCase()]
          } else if (entity.startsWith('#')) {
            replacement = NUMERIC_ENTITY_MAP[entity.slice(1)]
          } else {
            replacement = NAMED_ENTITY_MAP[entity.toLowerCase()]
          }

          if (replacement !== undefined) {
            result += replacement
            index = semicolonIndex + 1
            continue
          }
        }
      }
      result += text[index]
      index += 1
    }
  } else {
    result = text
  }

  // Strip zero-width Unicode characters.
  return result.replace(/[\u200B\u200C\u200D]/g, '')
}
