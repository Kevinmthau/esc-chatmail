// Chat-bubble text processing pipeline.
// Ports ChatBubbleTextProcessor and its HTML→plain-text extraction
// helpers (removeConsecutivePlainTextQuoteLines, residual quote markers,
// header quote blocks).

import { decodeHtmlEntities } from './decode'
import { removeRepeatedSignature } from './repeatedSignature'
import { removeTrailingContactSignature } from './signature'
import {
  extractPlainTextFromHtml,
  isHtmlTextQuoteAttributionLine,
  removeStandaloneQuoteAttributionLines,
} from './htmlText'
import {
  EMAIL_ADDRESS_PATTERN,
  FROM_HEADER_PREFIXES,
  SENT_OR_DATE_HEADER_PREFIXES,
  TO_HEADER_PREFIXES,
} from './patterns'
import { extractDisplayText } from './rawSource'
import { cleanedHtmlForProcessing, hasGenuineRichContent } from './richContent'
import {
  extractQuotes,
  formatSignOffLineBreaks,
  unwrapEmailLineBreaks,
  type QuotedPart,
} from './text'

export type BubbleInputKind = 'html' | 'plainText' | 'autoDetectHTML'

export interface BubbleOptions {
  inputKind: BubbleInputKind
  sanitizeRawEmailSource?: boolean
  decodeHTMLEntities?: boolean
  formatSignOffLineBreaks?: boolean
  classifyRichContent?: boolean
}

export interface BubbleResult {
  mainText: string | null
  quotedParts: QuotedPart[]
  hasRichContent: boolean
}

// What ICU's `\s` matches, all of it in the Basic Multilingual Plane, as iOS's
// `ChatBubbleTextProcessor.containsHTMLTags` writes it out (measured there over every code
// point): tab through carriage return, space, U+0085, U+00A0, U+1680, U+2000 through U+200A,
// U+2028, U+2029, U+202F, U+205F and U+3000. JavaScript's `\s` is another set: it leaves out
// U+0085 and takes U+FEFF.
function isRegexWhiteSpace(unit: number): boolean {
  return (
    (unit >= 0x09 && unit <= 0x0d) ||
    unit === 0x20 ||
    unit === 0x85 ||
    unit === 0xa0 ||
    unit === 0x1680 ||
    (unit >= 0x2000 && unit <= 0x200a) ||
    unit === 0x2028 ||
    unit === 0x2029 ||
    unit === 0x202f ||
    unit === 0x205f ||
    unit === 0x3000
  )
}

// What ICU's `$` takes as a line terminator: line feed through carriage return, U+0085, U+2028
// and U+2029.
function isRegexLineTerminator(unit: number): boolean {
  return (unit >= 0x0a && unit <= 0x0d) || unit === 0x85 || unit === 0x2028 || unit === 0x2029
}

function isAsciiLetter(unit: number): boolean {
  return (unit >= 0x41 && unit <= 0x5a) || (unit >= 0x61 && unit <= 0x7a)
}

function isAsciiLetterOrDigit(unit: number): boolean {
  return isAsciiLetter(unit) || (unit >= 0x30 && unit <= 0x39)
}

/**
 * Whether `text` holds what reads as an HTML tag, while `5 < 10 > 3` does not: a `<name>`, a
 * `<name` and white space with a `>` anywhere after them, a `</name>`, or a `<name`, optionally
 * white space and then no `>` or line feed, ending the text. A name is an ASCII letter, then
 * ASCII letters and digits.
 *
 * A port of iOS's `ChatBubbleTextProcessor.containsHTMLTags`, rule for rule, which gives the
 * answer of the ICU regex both platforms used:
 * `<[a-zA-Z][a-zA-Z0-9]*(?:\s[^>]*)?>|</[a-zA-Z][a-zA-Z0-9]*>|<[a-zA-Z][a-zA-Z0-9]*(?:\s[^>\n]*)?$`.
 * Run as a JavaScript regex it read to the end of the text from every `<name` and white space
 * with no `>` after it (quadratic: 69 ms at 24 KB on the bubble's render path), and it answered
 * as ICU does not, because JavaScript's `\s` is another set and its `$` without the `m` flag
 * matches at the end only, where ICU's also matches before one line terminator that ends the
 * text. This reads the text a fixed number of times and answers as ICU does; the golden corpus's
 * `htmlTagDetectionCases` hold both platforms to it.
 */
export function containsHtmlTags(text: string): boolean {
  const count = text.length
  // ICU's `$` also matches before a final `\r\n`; from before its `\n` the answers are the same,
  // because `\r` is white space and stops nothing, so that case is not written out.
  const endAnchors = [count]
  if (count >= 1 && isRegexLineTerminator(text.charCodeAt(count - 1))) {
    endAnchors.push(count - 1)
  }
  const lastGreaterThan = text.lastIndexOf('>')
  // For each end anchor, the last `>` or line feed before it: a tag start's line reaches that
  // anchor only from after it.
  const anchors = endAnchors.map((anchor) => {
    let lastStop = anchor - 1
    while (lastStop >= 0) {
      const unit = text.charCodeAt(lastStop)
      if (unit === 0x3e || unit === 0x0a) break
      lastStop -= 1
    }
    return { anchor, lastStop }
  })

  let index = 0
  while (index < count) {
    if (text.charCodeAt(index) !== 0x3c) {
      index += 1
      continue
    }
    const next = index + 1
    if (next >= count) return false
    const nextUnit = text.charCodeAt(next)
    if (isAsciiLetter(nextUnit)) {
      let nameEnd = next + 1
      while (nameEnd < count && isAsciiLetterOrDigit(text.charCodeAt(nameEnd))) nameEnd += 1
      if (endAnchors.includes(nameEnd)) return true
      if (nameEnd < count) {
        const following = text.charCodeAt(nameEnd)
        if (following === 0x3e) return true
        if (isRegexWhiteSpace(following)) {
          if (lastGreaterThan > nameEnd) return true
          for (const { anchor, lastStop } of anchors) {
            if (anchor > nameEnd && lastStop <= nameEnd) return true
          }
        }
      }
      // Nothing from here to `nameEnd` is a `<`.
      index = nameEnd
    } else if (nextUnit === 0x2f && next + 1 < count && isAsciiLetter(text.charCodeAt(next + 1))) {
      let nameEnd = next + 2
      while (nameEnd < count && isAsciiLetterOrDigit(text.charCodeAt(nameEnd))) nameEnd += 1
      if (nameEnd < count && text.charCodeAt(nameEnd) === 0x3e) return true
      index = nameEnd
    } else {
      index = next
    }
  }
  return false
}

/** Master entry point mirroring ChatBubbleTextProcessor.process. */
export function processChatBubbleText(
  content: string | null | undefined,
  options: BubbleOptions,
): BubbleResult {
  if (content === null || content === undefined || content.length === 0) {
    return { mainText: null, quotedParts: [], hasRichContent: false }
  }

  const requestedKind = options.inputKind
  const inputKind: BubbleInputKind =
    requestedKind === 'autoDetectHTML'
      ? containsHtmlTags(content)
        ? 'html'
        : 'plainText'
      : requestedKind

  if (inputKind === 'html') {
    return processHtml(
      content,
      options.decodeHTMLEntities ?? true,
      options.formatSignOffLineBreaks ?? true,
      options.classifyRichContent ?? false,
    )
  }

  return processPlainText(
    content,
    options.sanitizeRawEmailSource ?? true,
    options.decodeHTMLEntities ?? true,
    options.formatSignOffLineBreaks ?? true,
  )
}

export function htmlCompatibilityFallback(
  html: string | null | undefined,
  classifyRichContent: boolean,
): BubbleResult {
  return processChatBubbleText(html, {
    inputKind: 'html',
    sanitizeRawEmailSource: false,
    decodeHTMLEntities: true,
    formatSignOffLineBreaks: true,
    classifyRichContent,
  })
}

export function plainTextOnlyFallback(
  text: string | null | undefined,
  sanitizeRawEmailSource = true,
  decodeHTMLEntitiesOption = true,
): BubbleResult {
  return processChatBubbleText(text, {
    inputKind: 'plainText',
    sanitizeRawEmailSource,
    decodeHTMLEntities: decodeHTMLEntitiesOption,
    formatSignOffLineBreaks: true,
    classifyRichContent: false,
  })
}

export function legacyAutoDetectedFallback(
  text: string | null | undefined,
  sanitizeRawEmailSource: boolean,
  classifyRichContent: boolean,
): BubbleResult {
  return processChatBubbleText(text, {
    inputKind: 'autoDetectHTML',
    sanitizeRawEmailSource,
    decodeHTMLEntities: true,
    formatSignOffLineBreaks: true,
    classifyRichContent,
  })
}

function processHtml(
  html: string,
  decodeEntities: boolean,
  formatSignOffs: boolean,
  classifyRichContent: boolean,
): BubbleResult {
  const cleanup = cleanedHtmlForProcessing(html)

  let plainText = extractPlainTextFromHtmlForBubble(
    cleanup.html,
    decodeEntities,
    formatSignOffs,
    cleanup.applyPlainTextQuoteRemoval,
    cleanup.applyTrailingContactSignatureRemoval,
    cleanup.stripStandaloneQuoteAttributionLines,
  )

  if (plainText === null) {
    plainText = extractPlainTextFromHtmlForBubble(html, decodeEntities, formatSignOffs, true)
  }

  if (cleanup.applyTrailingContactSignatureRemoval && plainText !== null) {
    plainText = removeRepeatedSignature(plainText, () => {
      // Only project the source for a surviving, corroborated contact block.
      // History is evidence for preview cleanup; canonical HTML remains untouched.
      const sourceText = extractPlainTextFromHtml(html)
      return extractQuotes(sourceText, false)
        .quotedParts.map((part) => part.text)
        .join('\n')
    })
  }

  const hasRichContent = classifyRichContent ? hasGenuineRichContent(cleanup.html) : false
  return {
    mainText: plainText,
    quotedParts: [],
    hasRichContent,
  }
}

function processPlainText(
  text: string,
  sanitizeRawEmailSource: boolean,
  decodeEntities: boolean,
  formatSignOffs: boolean,
): BubbleResult {
  let processed = text
  if (sanitizeRawEmailSource) {
    processed = extractDisplayText(processed)
  }

  if (decodeEntities) {
    processed = decodeHtmlEntities(processed)
  }

  const unwrapped = unwrapEmailLineBreaks(processed)
  const extractionResult = extractQuotes(unwrapped)
  const mainContent = formatSignOffs
    ? formatSignOffLineBreaks(extractionResult.mainContent)
    : extractionResult.mainContent
  const trimmed = mainContent.trim()

  return {
    mainText: trimmed.length === 0 ? null : trimmed,
    quotedParts: extractionResult.quotedParts,
    hasRichContent: false,
  }
}

// MARK: - HTML → bubble text (ChatBubbleTextProcessor.extractPlainTextFromHTML)

// Retained tables, headings, lists and media carry context lost by text extraction.
// Leave those documents to DOM cleanup, including its content-preservation guards.
const TEXT_SIGNATURE_PROTECTED_STRUCTURE_PATTERN =
  /<\s*(?:table|thead|tbody|tfoot|tr|td|th|h[1-6]|ul|ol|li|dl|dt|dd|figure|figcaption|img|picture|svg|video|audio|object|embed|iframe|canvas)\b|\b(?:src|srcset|background|poster)\s*=|cid:|url\s*\(/i

function extractPlainTextFromHtmlForBubble(
  html: string,
  decodeEntities: boolean,
  formatSignOffs: boolean,
  applyPlainTextQuoteRemoval: boolean,
  applyTrailingContactSignatureRemoval = false,
  stripStandaloneQuoteAttributionLines = false,
): string | null {
  const extracted = extractPlainTextFromHtml(html)
  if (extracted.length === 0) return null

  const decoded = decodeEntities ? decodeHtmlEntities(extracted) : extracted
  const textBeforeUnwrap = applyPlainTextQuoteRemoval
    ? decoded
    : removeConsecutivePlainTextQuoteLines(decoded)
  const contactCleaned =
    applyTrailingContactSignatureRemoval && !TEXT_SIGNATURE_PROTECTED_STRUCTURE_PATTERN.test(html)
      ? removeTrailingContactSignature(textBeforeUnwrap)
      : textBeforeUnwrap
  const unwrapped = unwrapEmailLineBreaks(contactCleaned)
  let quoteRemoved: string
  if (applyPlainTextQuoteRemoval) {
    quoteRemoved = extractQuotes(unwrapped).mainContent
  } else {
    const headerRemoved = removePlainTextHeaderQuoteBlocks(unwrapped)
    // The containers-only rescue leaves the attribution line of the removed
    // blockquote behind; dropping just that line keeps the bottom-posted reply.
    const attributionRemoved = stripStandaloneQuoteAttributionLines
      ? removeStandaloneQuoteAttributionLines(headerRemoved)
      : headerRemoved
    quoteRemoved = removeResidualHtmlTextQuoteMarkers(attributionRemoved)
  }
  const formatted = formatSignOffs ? formatSignOffLineBreaks(quoteRemoved) : quoteRemoved
  const trimmed = formatted.trim()
  return trimmed.length === 0 ? null : trimmed
}

function removeConsecutivePlainTextQuoteLines(text: string): string {
  const lines = text.split('\n')
  if (lines.length <= 1) return text

  let consecutiveQuoteLineCount = 0
  for (let index = 0; index < lines.length; index++) {
    const trimmed = lines[index]!.trim()
    if (trimmed.startsWith('>')) {
      consecutiveQuoteLineCount += 1
      if (consecutiveQuoteLineCount >= 2) {
        let firstQuoteLineIndex = index - consecutiveQuoteLineCount + 1
        if (firstQuoteLineIndex > 0) {
          const precedingLine = lines[firstQuoteLineIndex - 1]!.trim()
          if (isHtmlTextQuoteAttributionLine(precedingLine)) {
            firstQuoteLineIndex -= 1
          }
        }
        return lines.slice(0, firstQuoteLineIndex).join('\n')
      }
    } else {
      consecutiveQuoteLineCount = 0
    }
  }

  return text
}

const RESIDUAL_HTML_TEXT_QUOTE_MARKER_PATTERNS: RegExp[] = [
  /(?:^|\n)\s*begin forwarded message:\s*/im,
  /(?:^|\n)\s*-{2,}\s*forwarded message\b[^\n]*/im,
  /\s-{2,}\s*forwarded message\b[^\n]*/im,
  /(?:^|\n)\s*-{2,}\s*original message\s*-{2,}[^\n]*/im,
  /(?:^|\n)\s*Am .{1,200}? schrieb .{1,120}\s*:\s*/im,
  /(?:^|\n)\s*Le .{1,200}? a écrit\s*:\s*/im,
  /(?:^|\n)\s*El .{1,200}? escribió\s*:\s*/im,
  /(?:^|\n)\s*Il .{1,200}? ha scritto\s*:\s*/im,
  /(?:^|\n)\s*Em .{1,200}? escreveu\s*:\s*/im,
  /(?:^|\n)\s*Op .{1,200}? schreef .{1,120}\s*:\s*/im,
]

function removeResidualHtmlTextQuoteMarkers(text: string): string {
  let earliest: { index: number; length: number } | null = null
  for (const pattern of RESIDUAL_HTML_TEXT_QUOTE_MARKER_PATTERNS) {
    const match = pattern.exec(text)
    if (!match) continue
    const candidate = { index: match.index, length: match[0].length }
    if (
      earliest === null ||
      candidate.index < earliest.index ||
      (candidate.index === earliest.index && candidate.length < earliest.length)
    ) {
      earliest = candidate
    }
  }

  if (earliest === null) return text
  return text.slice(0, earliest.index)
}

function removePlainTextHeaderQuoteBlocks(text: string): string {
  const lines = text.split('\n')
  if (lines.length <= 1) return text

  const lineStartOffsets: number[] = []
  let runningOffset = 0
  for (let index = 0; index < lines.length; index++) {
    lineStartOffsets.push(runningOffset)
    runningOffset += lines[index]!.length
    if (index < lines.length - 1) {
      runningOffset += 1
    }
  }

  for (let index = 0; index < lines.length; index++) {
    const trimmed = lines[index]!.trim()
    if (trimmed.length === 0) continue

    const lowercased = trimmed.toLowerCase()
    if (!FROM_HEADER_PREFIXES.some((prefix) => lowercased.startsWith(prefix))) {
      continue
    }

    if (index === 0 || lines[index - 1]!.trim().length > 0) {
      continue
    }

    let sawTo = false
    let sawSentOrDate = false
    let sawEmailAddress = containsHtmlTextEmailAddress(trimmed)
    const upperBound = Math.min(lines.length, index + 24)

    if (index + 1 < upperBound) {
      for (let candidateIndex = index + 1; candidateIndex < upperBound; candidateIndex++) {
        const candidate = lines[candidateIndex]!.trim()
        if (candidate.length === 0) continue

        const candidateLower = candidate.toLowerCase()
        if (TO_HEADER_PREFIXES.some((prefix) => candidateLower.startsWith(prefix))) {
          sawTo = true
        }
        if (SENT_OR_DATE_HEADER_PREFIXES.some((prefix) => candidateLower.startsWith(prefix))) {
          sawSentOrDate = true
        }
        if (containsHtmlTextEmailAddress(candidate)) {
          sawEmailAddress = true
        }

        if (sawTo && sawSentOrDate && sawEmailAddress) {
          return text.slice(0, lineStartOffsets[index])
        }
      }
    }
  }

  return text
}

function containsHtmlTextEmailAddress(text: string): boolean {
  return EMAIL_ADDRESS_PATTERN.test(text)
}
