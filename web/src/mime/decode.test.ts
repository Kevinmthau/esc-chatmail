import { describe, expect, it } from 'vitest'
import {
  MAXIMUM_ENCODED_LINE_LENGTH,
  base64UrlDecodeToBytes,
  base64UrlDecodeToString,
  decodeHtmlEntities,
  decodeQuotedPrintable,
  charsetOf,
  decodeTransferEncoding,
  isProvablyDecoded,
} from './decode'

function b64url(text: string): string {
  return btoa(text).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

describe('base64UrlDecode', () => {
  it('decodes URL-safe alphabet (- and _)', () => {
    // 0xfb 0xef 0xbe encodes to "++++" in standard base64 → "----" URL-safe.
    expect(base64UrlDecodeToBytes('----')).toEqual(new Uint8Array([0xfb, 0xef, 0xbe]))
    expect(base64UrlDecodeToBytes('____')).toEqual(new Uint8Array([0xff, 0xff, 0xff]))
  })

  it('re-pads unpadded payloads', () => {
    expect(base64UrlDecodeToString(b64url('hi'))).toBe('hi')
    expect(base64UrlDecodeToString(b64url('hello'))).toBe('hello')
    expect(base64UrlDecodeToString(b64url('hell'))).toBe('hell')
  })

  it('strips incidental whitespace before decoding', () => {
    const encoded = b64url('hello world')
    const noisy = `${encoded.slice(0, 4)}\r\n${encoded.slice(4, 8)}\t ${encoded.slice(8)}`
    expect(base64UrlDecodeToString(noisy)).toBe('hello world')
  })

  it('decodes multibyte UTF-8', () => {
    expect(base64UrlDecodeToString(b64url(unescape(encodeURIComponent('héllo — ✓'))))).toBe(
      'héllo — ✓',
    )
  })

  it('returns null for undecodable payloads', () => {
    expect(base64UrlDecodeToBytes('a')).toBeNull()
    expect(base64UrlDecodeToString('!!!!')).toBeNull()
  })
})

describe('decodeQuotedPrintable', () => {
  it('decodes hex escapes', () => {
    expect(decodeQuotedPrintable('a=3Db')).toBe('a=b')
    expect(decodeQuotedPrintable('=3Chtml=3E')).toBe('<html>')
    expect(decodeQuotedPrintable('you=27ll')).toBe("you'll")
  })

  it('decodes lowercase hex escapes', () => {
    expect(decodeQuotedPrintable('a=3db')).toBe('a=b')
  })

  it('removes soft line breaks (=\\n and =\\r\\n)', () => {
    expect(decodeQuotedPrintable('foo=\nbar')).toBe('foobar')
    expect(decodeQuotedPrintable('foo=\r\nbar')).toBe('foobar')
  })

  it('keeps literal = when not a valid escape', () => {
    expect(decodeQuotedPrintable('a=zb')).toBe('a=zb')
    expect(decodeQuotedPrintable('trailing=')).toBe('trailing=')
  })

  it('decodes multibyte UTF-8 escape sequences', () => {
    expect(decodeQuotedPrintable('caf=C3=A9')).toBe('café')
  })
})

describe('isProvablyDecoded', () => {
  const bytes = (text: string) => new TextEncoder().encode(text)

  it('reads an = that QP cannot write as proof', () => {
    expect(isProvablyDecoded(bytes('<a href="x">'))).toBe(true)
    expect(isProvablyDecoded(bytes('price = 10'))).toBe(true)
    expect(isProvablyDecoded(bytes('a=zb'))).toBe(true)
  })

  it('reads hex escapes, soft breaks and a trailing = as possible QP', () => {
    expect(isProvablyDecoded(bytes('caf=C3=A9 and =3d'))).toBe(false)
    expect(isProvablyDecoded(bytes('abc=\ndef=\r\nghi'))).toBe(false)
    expect(isProvablyDecoded(bytes('trailing='))).toBe(false)
    expect(isProvablyDecoded(bytes('?id=12345'))).toBe(false)
  })

  // A line is measured without its line break, and 76 characters is still
  // QP's to write.
  // Revert-check: counting a carriage return toward the line in
  // `isProvablyDecoded` fails this test.
  it('measures a line without its line break', () => {
    const line = 'a'.repeat(MAXIMUM_ENCODED_LINE_LENGTH)
    expect(isProvablyDecoded(bytes(line))).toBe(false)
    expect(isProvablyDecoded(bytes(`${line}\r\n${line}\n${line}`))).toBe(false)
    expect(isProvablyDecoded(bytes(`${line}a`))).toBe(true)
  })
})

describe('decodeTransferEncoding', () => {
  const qp = [{ name: 'Content-Transfer-Encoding', value: 'quoted-printable' }]

  it('decodes QP when the header says quoted-printable', () => {
    expect(decodeTransferEncoding('a=3Db', qp)).toBe('a=b')
  })

  // A part with no Content-Transfer-Encoding is 7bit; the guess that decoded
  // it turned `?id=12345` into `?id`, U+0012, `345`.
  // Revert-check: decoding a header-less part when it looks like QP, in
  // `decodeTransferEncoding`, fails this test.
  it('leaves a part with no header as it is', () => {
    expect(decodeTransferEncoding('a=3Db', undefined)).toBe('a=3Db')
    expect(decodeTransferEncoding('reset?id=12345\n=====\n', undefined)).toBe(
      'reset?id=12345\n=====\n',
    )
  })

  // Its `=3D`s decode cleanly (no control gained, still UTF-8), so only the
  // proof (`="`) keeps it.
  // Revert-check: dropping the `isProvablyDecoded` check in
  // `decodeTransferEncoding` fails this test.
  it('keeps a QP-labelled part whose text proves it was decoded', () => {
    const html = '<a href="https://example.com/reset?ref=3Dhome">Reset a=3Db</a>'
    expect(decodeTransferEncoding(html, qp)).toBe(html)
  })

  // A second decode of decoded text gains a control character or invalid
  // UTF-8; such a decode is refused. Clean hex (`=20`) is still decoded: the
  // case left open until a format=full capture settles Gmail's contract.
  // Revert-check: dropping the `decodeDamages` check in
  // `decodeTransferEncoding` fails this test.
  it('keeps a QP-labelled part whose decode would damage it', () => {
    expect(decodeTransferEncoding('reset?id=12345', qp)).toBe('reset?id=12345')
    expect(decodeTransferEncoding('pwd=AbCd', qp)).toBe('pwd=AbCd')
    expect(decodeTransferEncoding('Total =20 items', qp)).toBe('Total   items')
  })

  // Two more proofs, from RFC 2045 §6.7: a line over 76 characters, and a
  // character above U+007F (QP is 7-bit). `?id=23456` decodes to a clean
  // `?id#456`, which the damage check lets through (review round 3).
  // Revert-check: dropping the line-length proof from `isProvablyDecoded`
  // fails this test's long line, and dropping the byte-above-0x7F proof fails
  // its é.
  it('keeps a QP-labelled part with a long line or a non-ASCII character', () => {
    const longLine =
      'Thanks for your order. You can follow it at https://shop.example.com/track?id=23456 at any time.'
    expect(longLine.length).toBeGreaterThan(MAXIMUM_ENCODED_LINE_LENGTH)
    expect(decodeTransferEncoding(longLine, qp)).toBe(longLine)
    const accented = 'Café: https://example.com/r?id=23456'
    expect(decodeTransferEncoding(accented, qp)).toBe(accented)
  })

  // HONEST SCOPE: the case left open on purpose. A short ASCII line whose
  // `=XX` decode to printable ASCII holds no proof and takes no damage, so it
  // is still decoded a second time if Gmail decoded it already, until a
  // format=full capture settles Gmail's contract. Removing no production
  // symbol fails this test; a rule that closes the case does.
  it('still decodes a short ASCII line with clean hex a second time', () => {
    expect(decodeTransferEncoding('Track it: https://example.com/r?id=23456', qp)).toBe(
      'Track it: https://example.com/r?id#456',
    )
  })

  // Genuine QP as an encoder writes it: lines of at most 76 characters joined
  // by soft breaks, `=` spelled `=3D`. Each line is measured from its own line
  // break.
  // Revert-check: not resetting the line's length at a line feed in
  // `isProvablyDecoded` fails this test.
  it('still decodes genuine QP with soft breaks', () => {
    const encoded =
      'Click <a href=3D"https://example.com/track?id=3D23456">here</a> to see =\n' +
      'your order status and the expected delivery date of every item in it.'
    expect(decodeTransferEncoding(encoded, qp)).toBe(
      'Click <a href="https://example.com/track?id=23456">here</a> to see ' +
        'your order status and the expected delivery date of every item in it.',
    )
  })

  it('does not decode when the header names another encoding', () => {
    const headers = [{ name: 'Content-Transfer-Encoding', value: '7bit' }]
    expect(decodeTransferEncoding('a=3Db', headers)).toBe('a=3Db')
  })
})

describe('charsetOf', () => {
  // The first `charset=` is the part's label even when it is empty, as iOS's
  // `TransferEncodingDecoder.charset` reads it.
  // Revert-check: moving on to the next parameter when the value is empty, in
  // `charsetOf`, fails this test.
  it('reads an empty first charset parameter as no label', () => {
    expect(
      charsetOf([{ name: 'Content-Type', value: 'text/plain; charset=; charset=koi8-r' }]),
    ).toBeUndefined()
  })
})

describe('decodeHtmlEntities', () => {
  it('decodes named entities', () => {
    expect(decodeHtmlEntities('Thank&nbsp;you &amp; goodbye')).toBe('Thank you & goodbye')
    expect(decodeHtmlEntities('&lt;tag&gt;')).toBe('<tag>')
  })

  it('decodes numeric and hex entities', () => {
    expect(decodeHtmlEntities('Price&#160;$100')).toBe('Price $100')
    expect(decodeHtmlEntities('Price&#x00A0;$100')).toBe('Price $100')
    expect(decodeHtmlEntities('&#8217;')).toBe("'")
  })

  it('strips zero-width characters and entities', () => {
    expect(decodeHtmlEntities('a&zwnj;b&#8204;c')).toBe('abc')
    expect(decodeHtmlEntities('a\u200Bb')).toBe('ab')
  })

  it('leaves unknown entities intact', () => {
    expect(decodeHtmlEntities('&unknown; stays')).toBe('&unknown; stays')
  })
})
