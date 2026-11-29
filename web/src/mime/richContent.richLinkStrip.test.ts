import { describe, expect, it } from 'vitest'
import { stripAppleRichLinkPreviews } from './richContent'
import { growthRatio } from '../test/growthRatio'

// `stripAppleRichLinkPreviews` is one pass over the original text, ported rule for rule from
// iOS's `RichContentClassifier` (architecture review 2026-11, content-pipeline-cpu#1). The old
// loop is kept here and must give the same answer on every document whose rich-link blocks are
// as Apple Mail writes them; on malformed input the two may differ.

function legacyFindMatchingClosingDiv(html: string, start: number): number | null {
  const lower = html.toLowerCase()
  let depth = 0
  let searchIndex = start
  while (searchIndex < html.length) {
    const nextOpen = lower.indexOf('<div', searchIndex)
    const nextClose = lower.indexOf('</div', searchIndex)
    if (nextOpen !== -1 && (nextClose === -1 || nextOpen < nextClose)) {
      depth += 1
      searchIndex = nextOpen + 4
    } else if (nextClose !== -1) {
      depth -= 1
      const closeTagEnd = html.indexOf('>', nextClose)
      if (closeTagEnd === -1) return null
      const afterClose = closeTagEnd + 1
      searchIndex = afterClose
      if (depth === 0) return afterClose
    } else {
      return null
    }
  }
  return null
}

function legacyStrip(html: string): string {
  let result = html
  let searchStart = 0
  while (searchStart < result.length) {
    const lower = result.toLowerCase()
    const markerIndex = lower.indexOf('apple-rich-link', searchStart)
    if (markerIndex === -1) break
    const divStart = lower.lastIndexOf('<div', markerIndex)
    if (divStart === -1) break
    const endIndex = legacyFindMatchingClosingDiv(result, divStart)
    if (endIndex === null) break
    result = result.slice(0, divStart) + result.slice(endIndex)
    searchStart = divStart
  }
  return result
}

const appleMailBlock =
  '<div class="apple-rich-link" role="link"><div>outer</div><div><div>nested</div>' +
  '<table><tr><td><img src="cid:IMG1"></td></tr></table>' +
  '<a href="https://example.com" role="button">Preview</a></div></div>'

/** SplitMix64, as the iOS suite's generator uses. */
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

const leaves = [
  'text ',
  '<p>para</p>',
  '<div>plain</div>',
  '<div><div>nested</div></div>',
  '<br>',
  '<table><tr><td>t</td></tr></table>',
  '<a href="https://example.com" role="button">link</a>',
  '<img src="cid:IMG">',
  '&nbsp;',
  '\u{1F600}',
]

function generateDocument(random: () => number): string {
  const pick = () => leaves[random() % leaves.length]
  const block = (depth: number): string => {
    const marker = ['apple-rich-link', 'Apple-Rich-Link', 'APPLE-RICH-LINK'][random() % 3]
    let inner = ''
    for (let i = 0; i < random() % 4; i++) {
      inner += pick()
      if (depth < 2 && random() % 4 === 0) inner += `<div>${pick()}</div>`
    }
    return `<div class="${marker}" role="link" draggable="true">${inner}</div>`
  }
  const content = (depth: number): string => {
    let text = ''
    for (let i = 0; i < random() % 6; i++) {
      const roll = random() % 10
      if (roll < 3) text += block(depth)
      else if (roll === 3 && depth < 3) text += `<div class="wrapper">${content(depth + 1)}</div>`
      else text += pick()
    }
    return text
  }
  return `<html><body>${content(0)}</body></html>`
}

describe('stripAppleRichLinkPreviews', () => {
  it('answers as the old loop did on Apple Mail blocks', () => {
    const substantial = 'Personal message text. '.repeat(30)
    const documents = [
      `<html><body><div>${substantial}</div>${appleMailBlock}<div>after</div></body></html>`,
      `<html><body>${appleMailBlock}${appleMailBlock}<p>between</p>${appleMailBlock}</body></html>`,
      `<div class="wrapper"><div>a</div>${appleMailBlock}<div>b</div></div>`,
      '<html><body><DIV CLASS="Apple-Rich-Link" draggable="true">x</DIV>tail</body></html>',
      '<html><body>no preview at all</body></html>',
    ]
    for (const html of documents) {
      expect(stripAppleRichLinkPreviews(html), html).toBe(legacyStrip(html))
    }
    expect(stripAppleRichLinkPreviews(`<div>a</div>${appleMailBlock}<div>b</div>`)).toBe(
      '<div>a</div><div>b</div>',
    )
  })

  it('answers as the old loop did on generated Apple Mail-shaped documents', () => {
    const random = makeRandom(0xa991en)
    let stripped = 0
    for (let i = 0; i < 4000; i++) {
      const html = generateDocument(random)
      const answer = stripAppleRichLinkPreviews(html)
      if (answer !== html) stripped += 1
      expect(answer, html).toBe(legacyStrip(html))
    }
    expect(stripped).toBeGreaterThan(1000)
  })

  // Revert-check: answering through `legacyStrip` in `stripAppleRichLinkPreviews` fails this.
  it('removes nothing for a marker in plain text after a run of blocks', () => {
    const html =
      '<div class="wrapper"><div>first</div><div>second</div><p>See apple-rich-link docs.</p></div>'
    expect(stripAppleRichLinkPreviews(html)).toBe(html)
    expect(legacyStrip(html)).not.toBe(html)
  })

  // Folds case as iOS does (Foundation's case-insensitive search takes U+212A KELVIN SIGN as `k`),
  // and keeps every index where a lowercase is longer (`İ`).
  // Revert-check: dropping \u212A from `asciiLowercase` fails the first; lowering with
  // `toLowerCase` fails the second.
  it('folds case as iOS does and cuts at the right place', () => {
    expect(
      stripAppleRichLinkPreviews('<div class="apple-rich-lin\u212A"><video></video></div>'),
    ).toBe('')
    expect(
      stripAppleRichLinkPreviews('\u0130\u0130\u0130<div class="apple-rich-link">x</div>tail'),
    ).toBe('\u0130\u0130\u0130tail')
  })

  it('ends the pass at a marker before any <div', () => {
    const html = `apple-rich-link mentioned first. ${appleMailBlock}`
    expect(stripAppleRichLinkPreviews(html)).toBe(html)
    expect(legacyStrip(html)).toBe(html)
  })

  // Each input is timed at n and 4n, and the larger may take at most 8 times as long: about 4
  // for one pass, about 16 for the old loop, which lowered the whole string at every block.
  // Revert-check: answering through `legacyStrip` in `stripAppleRichLinkPreviews` fails this.
  it('is linear on crafted input', () => {
    const shapes: [string, (count: number) => string][] = [
      ['blocks', (count) => '<div class="apple-rich-link">x</div>'.repeat(count)],
      [
        'plain blocks before a marker',
        (count) => `<div>${'<div>x</div>'.repeat(count)}apple-rich-link</div>`,
      ],
    ]
    for (const [name, input] of shapes) {
      expect(growthRatio(input(1000), input(4000), stripAppleRichLinkPreviews), name).toBeLessThan(
        8,
      )
    }
    // Seven rounds of runs of 50 ms or more, under a full parallel run: past the 5 s default.
  }, 60_000)
})
