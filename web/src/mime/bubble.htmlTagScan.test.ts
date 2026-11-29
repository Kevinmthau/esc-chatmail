import { describe, expect, it } from 'vitest'
import { containsHtmlTags } from './bubble'
import { growthRatio } from '../test/growthRatio'

// `containsHtmlTags` is a port of iOS's `ChatBubbleTextProcessor.containsHTMLTags` (architecture
// review 2026-11, content-pipeline-cpu#1). It must give the answer of the ICU regex the iOS app
// used. JavaScript cannot run ICU, so the regex is rewritten here with ICU's two rules spelled
// out: its `\s` set, and its `$` without multiline (the end, or before one line terminator that
// ends the text, `\r\n` counted as one).
const icuSpace =
  '[\\t\\n\\v\\f\\r \\u0085\\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000]'
const icuEnd = '(?=(?:\\r\\n|[\\n\\v\\f\\r\\u0085\\u2028\\u2029])?$)'
const icuEquivalentPattern = new RegExp(
  `<[a-zA-Z][a-zA-Z0-9]*(?:${icuSpace}[^>]*)?>|<\\/[a-zA-Z][a-zA-Z0-9]*>|<[a-zA-Z][a-zA-Z0-9]*(?:${icuSpace}[^>\\n]*)?${icuEnd}`,
)

/** The regex the web app ran until 2026-11-28, JavaScript's `\s` and `$`. */
const legacyPattern =
  /<[a-zA-Z][a-zA-Z0-9]*(?:\s[^>]*)?>|<\/[a-zA-Z][a-zA-Z0-9]*>|<[a-zA-Z][a-zA-Z0-9]*(?:\s[^>\n]*)?$/

/** SplitMix64. */
function makeRandom(seed: bigint): () => number {
  let state = seed
  const mask = (1n << 64n) - 1n
  return () => {
    state = (state + 0x9e3779b97f4a7c15n) & mask
    let z = state
    z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & mask
    z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & mask
    return Number((z ^ (z >> 31n)) & 0xffffffn)
  }
}

const pieces = [
  '<',
  '<',
  '<',
  '>',
  '/',
  'a',
  'B',
  'z',
  '1',
  '9',
  ' ',
  '\t',
  '\n',
  '\r',
  '\r\n',
  '\u000b',
  '\u000c',
  '\u0085',
  ' ',
  ' ',
  ' ',
  '　',
  '​',
  ' ',
  ' ',
  '﻿',
  '-',
  '!',
  'é',
  '\u{1F600}',
  'x',
  '_',
  '<a',
  '</a',
  '<br',
  '<p>',
  '</p>',
  '<a href=',
  '5 < 10',
]

describe('containsHtmlTags', () => {
  it('answers as the ICU regex did over generated text', () => {
    const random = makeRandom(0x7a65n)
    let matched = 0
    for (let round = 0; round < 60000; round++) {
      const maxPieces = round % 3 === 0 ? 40 : 10
      const allowsGreaterThan = round % 2 === 0
      let text = ''
      const length = random() % (maxPieces + 1)
      while ([...text].length < length) {
        const piece = pieces[random() % pieces.length] ?? ''
        if (!allowsGreaterThan && piece.includes('>')) continue
        text += piece
      }
      const expected = icuEquivalentPattern.test(text)
      if (expected) matched += 1
      expect(containsHtmlTags(text), JSON.stringify(text)).toBe(expected)
    }
    expect(matched).toBeGreaterThan(1000)
    expect(matched).toBeLessThan(59000)
  })

  // Where JavaScript's regex and ICU's disagree, the scan answers as ICU: the golden corpus's
  // `htmlTagDetectionCases` replay these on both platforms.
  // Revert-check: answering through `legacyPattern` in `containsHtmlTags` fails this.
  it('answers as ICU where the old JavaScript regex did not', () => {
    const cases: [string, boolean][] = [
      ['<a x\n', true],
      ['<a x\r\n', true],
      ['<a\u0085x>', true],
      ['<a﻿x>', false],
    ]
    for (const [text, icu] of cases) {
      expect(containsHtmlTags(text), JSON.stringify(text)).toBe(icu)
      expect(legacyPattern.test(text), JSON.stringify(text)).not.toBe(icu)
    }
  })

  // A body of `<a` lines: the regex read to the end from every one. The same input is timed at n
  // and 4n; the larger may take at most 8 times as long (about 4 linear, about 16 quadratic).
  // Revert-check: answering through `legacyPattern` in `containsHtmlTags` fails this.
  it('is linear on a body of unclosed tag starts', () => {
    const small = '<a\n'.repeat(5000) + 'x'
    const large = '<a\n'.repeat(20000) + 'x'
    expect(containsHtmlTags(small)).toBe(true)
    expect(growthRatio(small, large, containsHtmlTags)).toBeLessThan(8)
    // Seven rounds of runs of 50 ms or more, under a full parallel run: past the 5 s default.
  }, 60_000)
})
