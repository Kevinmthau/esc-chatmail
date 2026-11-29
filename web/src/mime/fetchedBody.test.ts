import { describe, expect, it } from 'vitest'
import corpusJson from '@fixtures/golden_message_corpus.json'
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
    // 日本語① in Shift_JIS; ① (87 40) is Windows-31J, which WHATWG reads the
    // label as.
    expect(
      decodeBodyCharset(
        new Uint8Array([0x93, 0xfa, 0x96, 0x7b, 0x8c, 0xea, 0x87, 0x40]),
        'shift_jis',
      ),
    ).toBe('日本語①')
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

  // RFC 2045's own example carries a comment after the label; TextDecoder
  // refused the label read with it, so 0x92 was U+FFFD where windows-1252
  // (iso-8859-1 as WHATWG reads it) makes it ’.
  // Revert-check: dropping the cut at a space or `(` in `charsetOf` fails this
  // test.
  it('ends the label at a comment', async () => {
    expect(
      charsetOf([{ name: 'Content-Type', value: 'text/plain; charset="windows-1252" (Western)' }]),
    ).toBe('windows-1252')
    const parsed = await parseGmailMessage(
      message(
        fetchedPart([{ name: 'Content-Type', value: 'text/plain; charset=iso-8859-1 (Western)' }]),
      ),
      {
        fetchLargeBody: () => Promise.resolve(base64Url(new Uint8Array([0x49, 0x92, 0x6d]))),
      },
    )
    expect(parsed?.plainText).toBe('I\u2019m')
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

interface BodyCharsetCase {
  id: string
  label: string
  bytesHex: string
  expected: string
  notes?: string
}

function bytesOfHex(hex: string): Uint8Array {
  const bytes = new Uint8Array(hex.length / 2)
  for (let index = 0; index < bytes.length; index += 1) {
    bytes[index] = Number.parseInt(hex.slice(index * 2, index * 2 + 2), 16)
  }
  return bytes
}

// Replays the golden corpus's `bodyCharsetCases`, which iOS replays in
// `GoldenCorpusReplayTests.testBodyCharsetCorpusReplay`.
describe('golden corpus: bodyCharsetCases', () => {
  const cases = (corpusJson as unknown as { bodyCharsetCases: BodyCharsetCase[] }).bodyCharsetCases

  it('has cases', () => {
    expect(cases.length).toBeGreaterThan(0)
  })

  it.each(cases.map((c) => [c.id, c] as const))('%s', (_id, scenario) => {
    expect(decodeBodyCharset(bytesOfHex(scenario.bytesHex), scenario.label), scenario.notes).toBe(
      scenario.expected,
    )
  })
})

describe('parseGmailMessage: QP-labelled parts fetched by attachmentId', () => {
  const qpHeaders = (type: string): GmailHeader[] => [
    { name: 'Content-Type', value: `${type}; charset=UTF-8` },
    { name: 'Content-Transfer-Encoding', value: 'quoted-printable' },
  ]

  // Revert-check: dropping the `decodeDamages` check in `fetchedBodyText`
  // fails this test.
  it('keeps a part whose decode would damage it as received', async () => {
    for (const text of ['reset?id=12345', 'pwd=AbCd']) {
      const parsed = await parseGmailMessage(message(fetchedPart(qpHeaders('text/plain'))), {
        fetchLargeBody: () => Promise.resolve(base64Url(new TextEncoder().encode(text))),
      })
      expect(parsed?.plainText, text).toBe(text)
    }
  })

  // The long-line and non-ASCII proofs on the fetched path (review round 3).
  // Revert-check: dropping the line-length proof from `isProvablyDecoded`
  // fails this test's long line, and dropping the byte-above-0x7F proof fails
  // its é.
  it('keeps a part with a long line or a non-ASCII character as received', async () => {
    const texts = [
      'Thanks for your order. You can follow it at https://shop.example.com/track?id=23456 at any time.',
      'Café: https://example.com/r?id=23456',
    ]
    for (const text of texts) {
      const parsed = await parseGmailMessage(message(fetchedPart(qpHeaders('text/plain'))), {
        fetchLargeBody: () => Promise.resolve(base64Url(new TextEncoder().encode(text))),
      })
      expect(parsed?.plainText, text).toBe(text)
    }
  })

  // Genuine QP of ISO-2022-JP is written with ESC (`=1B$B…=1B(B`); under an
  // `iso-2022` label ESC, SO and SI are no damage.
  // Revert-check: passing `false` for `allowsIso2022Controls` in
  // `fetchedBodyText` fails this test.
  it('decodes QP of ISO-2022-JP and reads it by its label', async () => {
    const part = fetchedPart([
      { name: 'Content-Type', value: 'text/plain; charset=ISO-2022-JP' },
      { name: 'Content-Transfer-Encoding', value: 'quoted-printable' },
    ])
    const parsed = await parseGmailMessage(message(part), {
      fetchLargeBody: () =>
        Promise.resolve(base64Url(new TextEncoder().encode('=1B$BF|K\\8l=1B(B'))),
    })
    expect(parsed?.plainText).toBe('日本語')
  })

  // Its `=3D`s decode cleanly (no control gained, still UTF-8), so only the
  // proof (`="`) keeps it.
  // Revert-check: dropping the `isProvablyDecoded` check in `fetchedBodyText`
  // fails this test.
  it('keeps a part whose bytes prove they were decoded verbatim', async () => {
    const html = '<a href="https://example.com/reset?ref=3Dhome">Reset a=3Db</a>'
    const part = { ...fetchedPart(qpHeaders('text/html')), mimeType: 'text/html' }
    const parsed = await parseGmailMessage(message(part), {
      fetchLargeBody: () => Promise.resolve(base64Url(new TextEncoder().encode(html))),
    })
    expect(parsed?.html).toBe(html)
  })
})

describe('parseGmailMessage: the embedded-HTML probe budget', () => {
  // A spent budget fetches nothing more, but inline raw source after it is
  // still read.
  // Revert-check: putting back `if (probeBudget.spent) return null` at the top
  // of `extractEmbeddedHtmlFromTextualBodies` fails this test.
  it('still reads candidates that cost no fetch after its budget', async () => {
    const rawSource = [
      'Content-Type: multipart/alternative; boundary="memo-boundary-123"',
      'MIME-Version: 1.0',
      '',
      '--memo-boundary-123',
      'Content-Type: text/html; charset="utf-8"',
      '',
      '<html><body><h1>HTML_TOKEN_AFTER_THE_BUDGET</h1></body></html>',
      '',
      '--memo-boundary-123--',
    ].join('\n')
    const parts: GmailPart[] = Array.from({ length: 20 }, (_, index) => ({
      partId: `${index}`,
      mimeType: 'text/plain',
      headers: [{ name: 'Content-Type', value: 'text/plain; charset=UTF-8' }],
      body: { size: 30_000, attachmentId: `att-${index}` },
    }))
    parts.push({
      partId: 'inline',
      mimeType: 'text/plain',
      headers: [{ name: 'Content-Type', value: 'text/plain; charset=UTF-8' }],
      body: { data: base64Url(new TextEncoder().encode(rawSource)) },
    })
    const parsed = await parseGmailMessage(
      message({ partId: '', mimeType: 'multipart/mixed', headers: addressHeaders, parts }),
      {
        fetchLargeBody: (_messageId, attachmentId) =>
          Promise.resolve(base64Url(new TextEncoder().encode(`Body of ${attachmentId}`))),
      },
    )
    expect(parsed?.html).toContain('HTML_TOKEN_AFTER_THE_BUDGET')
  })

  // An unnamed binary part, or one whose type only its header gives, can hold
  // no raw source, so the probe never fetches it (iOS
  // testSalvageProbe_fetchesNoPartThatCannotHoldRawSource).
  // Revert-check: dropping the `canContainEmbeddedRawSourceHtml` guard in
  // `decodedTextualBody` fails this test.
  it('fetches no part that cannot hold raw source', async () => {
    const parts: GmailPart[] = [
      {
        partId: '0',
        mimeType: 'text/plain',
        headers: [{ name: 'Content-Type', value: 'text/plain; charset=UTF-8' }],
        body: { size: 30_000, attachmentId: 'att-body' },
      },
      {
        partId: 'binary',
        mimeType: 'application/octet-stream',
        headers: [{ name: 'Content-Type', value: 'application/octet-stream' }],
        body: { size: 30_000, attachmentId: 'att-binary' },
      },
      {
        partId: 'header-typed',
        mimeType: '',
        headers: [{ name: 'Content-Type', value: 'application/pdf' }],
        body: { size: 30_000, attachmentId: 'att-header-typed' },
      },
    ]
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

    expect(parsed?.plainText).toBe('Body of att-body')
    expect(fetched).toEqual(['att-body'])
  })

  // A container with a filename is a file, so the probe neither reads it nor
  // walks into it, as iOS's does not (testSalvageProbe_doesNotWalkIntoANamedContainer).
  // The fixture is a named multipart/mixed, which no mainstream client is
  // known to write; a forwarded message comes as message/rfc822, which both
  // platforms already skip as a file.
  // Revert-check: leaving containers out of the `isFileContentPart` check in
  // `extractEmbeddedHtmlFromTextualBodies`, as `isAttachmentPart` does, fails
  // this test.
  it('does not walk into a named container', async () => {
    const rawSource = [
      'Content-Type: multipart/alternative; boundary="memo-boundary-123"',
      'MIME-Version: 1.0',
      '',
      '--memo-boundary-123',
      'Content-Type: text/html; charset="utf-8"',
      '',
      '<html><body><h1>HTML_TOKEN_INSIDE_A_FILE</h1></body></html>',
      '',
      '--memo-boundary-123--',
    ].join('\n')
    const parts: GmailPart[] = [
      {
        partId: '0',
        mimeType: 'text/plain',
        headers: [{ name: 'Content-Type', value: 'text/plain; charset=UTF-8' }],
        body: { data: base64Url(new TextEncoder().encode('Hi.')) },
      },
      {
        partId: '1',
        mimeType: 'multipart/mixed',
        filename: 'forwarded.eml',
        headers: [{ name: 'Content-Type', value: 'multipart/mixed; boundary=b' }],
        parts: [
          {
            partId: '1.0',
            mimeType: 'text/plain',
            headers: [{ name: 'Content-Type', value: 'text/plain; charset=UTF-8' }],
            body: { data: base64Url(new TextEncoder().encode(rawSource)) },
          },
        ],
      },
    ]
    const parsed = await parseGmailMessage(
      message({ partId: '', mimeType: 'multipart/mixed', headers: addressHeaders, parts }),
      { fetchLargeBody: () => Promise.reject(new Error('no fetch expected')) },
    )
    expect(parsed?.html).toBeNull()
  })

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
