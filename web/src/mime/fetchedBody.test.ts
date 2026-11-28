import { describe, expect, it } from 'vitest'
import type { GmailHeader, GmailMessage, GmailPart } from '../gmail/types'
import { charsetOf, decodeBodyCharset } from './fetchedBody'
import { EMBEDDED_HTML_PROBE_FETCH_BUDGET, parseGmailMessage } from './parse'

// Ports MessageProcessorTransferDecodingTests' fetched-part cases and
// MessageProcessorLargeBodyFetchTests' probe budget.

function base64Url(bytes: Uint8Array): string {
  let binary = ''
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

const addressHeaders: GmailHeader[] = [
  { name: 'From', value: 'Alice Smith <alice@example.com>' },
  { name: 'To', value: 'me@example.com' },
  { name: 'Subject', value: 'Fetched part' },
]

function message(payload: GmailPart): GmailMessage {
  return {
    id: 'm-fetched',
    threadId: 't-fetched',
    labelIds: ['INBOX'],
    internalDate: '1700000000000',
    payload,
  }
}

function fetchedPart(headers: GmailHeader[]): GmailPart {
  return {
    partId: '',
    mimeType: 'text/plain',
    headers: [...addressHeaders, ...headers],
    body: { size: 30_000, attachmentId: 'att-fetched' },
  }
}

describe('decodeBodyCharset', () => {
  // Revert-check: removing the label's step (`strictDecode(bytes, label)`
  // after strict UTF-8) from `decodeBodyCharset` fails this test.
  it('reads legacy charsets by their label', () => {
    expect(decodeBodyCharset(new Uint8Array([0x63, 0x61, 0x66, 0xe9]), 'windows-1252')).toBe('café')
    // 日本語 in Shift_JIS.
    expect(
      decodeBodyCharset(new Uint8Array([0x93, 0xfa, 0x96, 0x7b, 0x8c, 0xea]), 'shift_jis'),
    ).toBe('日本語')
  })

  // ISO-2022-JP is 7-bit, so its bytes are valid UTF-8.
  // Revert-check: removing the ISO-2022 branch of `decodeBodyCharset` fails
  // this test.
  it('reads ISO-2022-JP by its label, not as UTF-8', () => {
    const iso2022 = new Uint8Array([
      0x1b, 0x24, 0x42, 0x46, 0x7c, 0x4b, 0x5c, 0x38, 0x6c, 0x1b, 0x28, 0x42,
    ])
    expect(decodeBodyCharset(iso2022, 'ISO-2022-JP')).toBe('日本語')
  })

  // Revert-check: moving the label's encoding ahead of strict UTF-8 in
  // `decodeBodyCharset` fails this test.
  it('keeps valid UTF-8 whatever the label', () => {
    expect(decodeBodyCharset(new TextEncoder().encode('café 日本'), 'windows-1252')).toBe(
      'café 日本',
    )
  })

  it('falls back to lossy UTF-8 for a label it does not know', () => {
    expect(decodeBodyCharset(new Uint8Array([0x61, 0xff]), 'x-no-such-charset')).toBe('a�')
  })

  it('reads the charset parameter', () => {
    expect(charsetOf([{ name: 'Content-Type', value: 'text/plain; charset="Shift_JIS"' }])).toBe(
      'shift_jis',
    )
    expect(charsetOf([{ name: 'Content-Type', value: 'text/plain' }])).toBeUndefined()
  })
})

describe('parseGmailMessage: parts fetched by attachmentId', () => {
  // Revert-check: reading the bytes as UTF-8 in `fetchedBodyText` (dropping
  // `decodeBodyCharset`) fails this test.
  it('reads a fetched windows-1252 part by its label', async () => {
    const parsed = await parseGmailMessage(
      message(fetchedPart([{ name: 'Content-Type', value: 'text/plain; charset=windows-1252' }])),
      {
        fetchLargeBody: () => Promise.resolve(base64Url(new Uint8Array([0x63, 0x61, 0x66, 0xe9]))),
      },
    )
    expect(parsed?.plainText).toBe('café')
  })

  // Revert-check: decoding the quoted-printable after the charset (on text) in
  // `fetchedBodyText` fails this test.
  it('decodes quoted-printable on the bytes, then reads them by their label', async () => {
    const parsed = await parseGmailMessage(
      message(
        fetchedPart([
          { name: 'Content-Type', value: 'text/plain; charset=windows-1252' },
          { name: 'Content-Transfer-Encoding', value: 'quoted-printable' },
        ]),
      ),
      {
        fetchLargeBody: () =>
          Promise.resolve(base64Url(new TextEncoder().encode('caf=E9 au lait'))),
      },
    )
    expect(parsed?.plainText).toBe('café au lait')
  })
})

describe('parseGmailMessage: the embedded-HTML probe budget', () => {
  // The main walk takes part one; the probe, which walked and fetched every
  // part, stops at its budget, and a spent budget finds nothing.
  // Revert-check: the `probeBudget.admitsFetch` guard in `decodedTextualBody`
  // fails this test (200 fetches).
  it('fetches at most one part plus its budget for 200 unnamed text parts', async () => {
    const parts: GmailPart[] = Array.from({ length: 200 }, (_, index) => ({
      partId: `${index}`,
      mimeType: 'text/plain',
      headers: [{ name: 'Content-Type', value: 'text/plain; charset=UTF-8' }],
      body: { size: 30_000, attachmentId: `att-${index}` },
    }))
    const fetched: string[] = []
    const parsed = await parseGmailMessage(
      message({ partId: '', mimeType: 'multipart/mixed', headers: addressHeaders, parts }),
      {
        fetchLargeBody: (_messageId, attachmentId) => {
          fetched.push(attachmentId)
          return Promise.resolve(base64Url(new TextEncoder().encode(`Body of ${attachmentId}`)))
        },
      },
    )

    expect(parsed?.plainText).toBe('Body of att-0')
    expect(parsed?.html).toBeNull()
    expect(fetched.length).toBeLessThanOrEqual(1 + EMBEDDED_HTML_PROBE_FETCH_BUDGET)
    expect(fetched.length).toBeGreaterThan(1)
  })
})
