// Rich-content classification and the HTML cleanup degradation chain.
// Ports: RichContentClassifier.hasGenuineRichContent (+ helpers),
// HTMLMeaningfulContentChecker, HTMLCleanupFallback.

import { removeQuotesFromHtml, type QuoteRemovalMode } from './html'
import { extractPlainTextFromHtml } from './htmlText'

// MARK: - Meaningful content check (HTMLMeaningfulContentChecker)

const MAX_HIDDEN_ELEMENT_STRIP_PASSES = 4

const HIDDEN_ELEMENT_PATTERNS: RegExp[] = [
  // Explicit hidden attribute.
  /<([a-zA-Z][a-zA-Z0-9]*)\b[^>]*\bhidden\b[^>]*>[\s\S]*?<\/\1>/gi,
  // Inline style patterns that are genuinely non-rendered.
  /<([a-zA-Z][a-zA-Z0-9]*)\b[^>]*style\s*=\s*['"][^'"]*(?:display\s*:\s*none|visibility\s*:\s*hidden|mso-hide\s*:\s*all|opacity\s*:\s*0(?:\.0+)?)[^'"]*['"][^>]*>[\s\S]*?<\/\1>/gi,
  // Hidden class conventions seen in email templates.
  /<([a-zA-Z][a-zA-Z0-9]*)\b[^>]*class\s*=\s*['"][^'"]*(?:\bm-hide\b|\bpreheader\b|\bpreview-text\b)[^'"]*['"][^>]*>[\s\S]*?<\/\1>/gi,
]

const INVISIBLE_CHARACTER_PATTERN = /(?:\u200B|\u200C|\u200D|\uFEFF|\u00A0|\s)+/g

function stripNonRenderableContent(html: string): string {
  let filtered = html
    .replace(/<!--[\s\S]*?-->/gi, '')
    .replace(/<head\b[^>]*>[\s\S]*?<\/head>/gi, '')

  for (const regex of HIDDEN_ELEMENT_PATTERNS) {
    for (let pass = 0; pass < MAX_HIDDEN_ELEMENT_STRIP_PASSES; pass++) {
      const updated = filtered.replace(regex, '')
      if (updated === filtered) {
        break
      }
      filtered = updated
    }
  }

  return filtered
}

function normalizeInvisibleText(text: string): string {
  const normalized = text
    .replace(/\u200B/g, '')
    .replace(/\u200C/g, '')
    .replace(/\u200D/g, '')
    .replace(/\uFEFF/g, '')
    .replace(/\u00A0/g, ' ')
    .replace(INVISIBLE_CHARACTER_PATTERN, '')

  return normalized.trim()
}

/** True when the HTML still renders something visible after hidden-content stripping. */
export function hasMeaningfulContent(html: string): boolean {
  const trimmed = html.trim()
  if (trimmed.length === 0) return false

  const renderableHTML = stripNonRenderableContent(trimmed)
  if (renderableHTML.trim().length === 0) return false

  // Image-only templates are still meaningful content.
  if (
    /<img/i.test(renderableHTML) ||
    /<svg/i.test(renderableHTML) ||
    /background-image/i.test(renderableHTML)
  ) {
    return true
  }

  const extracted = extractPlainTextFromHtml(renderableHTML)
  return normalizeInvisibleText(extracted).length > 0
}

// MARK: - Cleanup degradation chain (HTMLCleanupFallback)

export interface HtmlProcessingCleanupResult {
  html: string
  /** True when every cleanup mode wiped the content and the original was kept. */
  applyPlainTextQuoteRemoval: boolean
  /** Rescue modes must retain content that signature cleanup removed. */
  applyTrailingContactSignatureRemoval: boolean
  /**
   * True only for the containers-only rescue: that mode skips marker
   * truncation, so a leftover attribution line must be dropped at the
   * text level (`removeStandaloneQuoteAttributionLines` in htmlText.ts). The
   * fuller modes already truncate attributions in the DOM, and running the
   * line filter on their output risks deleting legitimate prose.
   */
  stripStandaloneQuoteAttributionLines: boolean
}

export function cleanedHtmlForCleanupModes(
  html: string,
  modes: QuoteRemovalMode[],
): { html: string; appliedMode: QuoteRemovalMode | null } {
  for (const mode of modes) {
    const cleaned = removeQuotesFromHtml(html, mode) ?? html
    if (hasMeaningfulContent(cleaned)) {
      return { html: cleaned, appliedMode: mode }
    }
  }

  return { html, appliedMode: null }
}

/**
 * ChatBubbleTextProcessor.cleanedHTMLForProcessing: try quote+signature removal,
 * then quote-only, then the containers-only rescue, falling back to the
 * original HTML.
 */
export function cleanedHtmlForProcessing(html: string): HtmlProcessingCleanupResult {
  // quotedContainersOnly is the quote-first-reply rescue: when marker
  // truncation wipes the whole body (attribution + blockquote first,
  // content after), removing just the quoted containers keeps the
  // content that follows them.
  const fallback = cleanedHtmlForCleanupModes(html, [
    'quotedAndSignatures',
    'quotedOnly',
    'quotedContainersOnly',
  ])
  return {
    html: fallback.html,
    applyPlainTextQuoteRemoval: fallback.appliedMode === null,
    applyTrailingContactSignatureRemoval: fallback.appliedMode === 'quotedAndSignatures',
    stripStandaloneQuoteAttributionLines: fallback.appliedMode === 'quotedContainersOnly',
  }
}

// MARK: - Rich content classification

function countOccurrences(needle: string, haystackLower: string): number {
  let count = 0
  let index = 0
  while (true) {
    const found = haystackLower.indexOf(needle, index)
    if (found === -1) break
    count += 1
    index = found + needle.length
  }
  return count
}

function countHtmlElements(lowercased: string): {
  imgCount: number
  tableCount: number
  cidCount: number
  linkCount: number
} {
  return {
    imgCount: countOccurrences('<img', lowercased),
    tableCount: countOccurrences('<table', lowercased),
    cidCount: countOccurrences('cid:', lowercased),
    linkCount: countOccurrences('<a ', lowercased) + countOccurrences('<a>', lowercased),
  }
}

function approximateTextContent(html: string): string {
  return html
    .replace(/<[^>]+>/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
}

function isSimpleDivWrappedText(html: string, lowercased: string): boolean {
  if (!lowercased.includes('<div')) return false

  const richIndicators = [
    '<table',
    '<img',
    '<video',
    '<iframe',
    '<object',
    '<embed',
    '<article',
    '<section',
    '<header',
    '<footer',
    '<nav',
    '<style',
    'background-image',
    'background:url',
    'background: url',
    'class="button',
    'class="btn',
    'class="cta',
    'role="button',
  ]

  for (const indicator of richIndicators) {
    if (lowercased.includes(indicator)) {
      return false
    }
  }

  const afterSimpleStrip = html.replace(
    /<\/?(?:div|span|br|p|a|b|i|strong|em|font|blockquote)[^>]*>/g,
    '',
  )

  const remainingTagCount = afterSimpleStrip.split('<').length - 1
  return remainingTagCount === 0
}

const TRANSACTIONAL_PATTERNS = [
  'security alert',
  'new sign-in',
  'new signin',
  "if this wasn't you",
  'if this was not you',
  'review activity',
  'verify your',
  'confirm your',
  'password reset',
  'reset your password',
  'one-time passcode',
  'one time passcode',
  'statement is ready',
  'account activity',
  'account number ending',
  'account ending in',
  'service message',
  'invoice',
  'receipt',
  'order confirmation',
  'tracking number',
  'payment receipt',
  'deposit declined',
  'daily deposit limit',
  'mobile check deposit',
]

function isLikelyTransactionalOrMarketingContent(
  lowercasedHTML: string,
  textContent: string,
  linkCount: number,
  hasNewsletterIndicators: boolean,
): boolean {
  if (textContent.length <= 200) return false

  if (hasNewsletterIndicators) {
    return true
  }

  const lowercasedText = textContent.toLowerCase()

  let transactionalHitCount = 0
  for (const pattern of TRANSACTIONAL_PATTERNS) {
    if (lowercasedText.includes(pattern) || lowercasedHTML.includes(pattern)) {
      transactionalHitCount += 1
    }
  }

  const hasNoReplyLanguage =
    lowercasedText.includes('do not reply') ||
    lowercasedText.includes("don't reply") ||
    lowercasedText.includes('do not respond') ||
    lowercasedText.includes("don't respond") ||
    lowercasedText.includes('noreply') ||
    lowercasedText.includes('no-reply')
  if (hasNoReplyLanguage) {
    transactionalHitCount += 1
  }

  if (linkCount >= 6) {
    return true
  }

  if (linkCount >= 2 && transactionalHitCount >= 1) {
    return true
  }

  if (transactionalHitCount >= 2) {
    return true
  }

  return transactionalHitCount >= 1 && textContent.length > 700
}

/**
 * Lowercases ASCII and U+212A KELVIN SIGN only, which keeps every index: `toLowerCase` can change a
 * string's length (`İ` becomes two code units), and the strip reads positions in the lowered copy
 * and slices the original at them. The needles it looks for are ASCII, and Foundation's
 * case-insensitive search, which iOS's strip uses, also matches the Kelvin sign as `k`.
 */
function asciiLowercase(text: string): string {
  return text.replace(/[A-Z\u212A]+/g, (run) => run.toLowerCase())
}

/**
 * The end (exclusive) of the `</div>` that matches the `<div` at `start`, with a depth counter so
 * nested divs are handled; `lower` is `html` lowered once by the caller. Each search's hit is kept
 * while it is still ahead of the walk, as iOS's `RichContentClassifier.findMatchingClosingDiv`
 * keeps it: searching for the next `</div` again from every `<div` before it (thousands of `<div`
 * in one attribute value ahead of one `</div`) was quadratic.
 */
function findMatchingClosingDiv(html: string, lower: string, start: number): number | null {
  let depth = 0
  let searchIndex = start
  // undefined: not searched yet; -1: searched, none from there on.
  let knownOpen: number | undefined
  let knownClose: number | undefined

  const next = (needle: string, known: number | undefined): number => {
    if (known !== undefined && (known === -1 || known >= searchIndex)) return known
    return lower.indexOf(needle, searchIndex)
  }

  while (searchIndex < html.length) {
    knownOpen = next('<div', knownOpen)
    knownClose = next('</div', knownClose)

    if (knownOpen !== -1 && (knownClose === -1 || knownOpen < knownClose)) {
      depth += 1
      searchIndex = knownOpen + 4
    } else if (knownClose !== -1) {
      depth -= 1
      const closeTagEnd = html.indexOf('>', knownClose)
      if (closeTagEnd === -1) return null
      const afterClose = closeTagEnd + 1
      searchIndex = afterClose
      if (depth === 0) {
        return afterClose
      }
    } else {
      return null
    }
  }

  return null
}

const RICH_LINK_MARKER = 'apple-rich-link'

/**
 * Strips Apple Mail "rich link" preview blocks (`<div class="apple-rich-link" ...>`) so a
 * personal message with a link is not read as a newsletter. A port of iOS's
 * `RichContentClassifier.stripAppleRichLinkPreviews`, rule for rule, and one pass over the
 * original text: for each marker, the nearest `<div` before it since the last removed block opens
 * the block, which runs to its matching `</div>`; the kept text is joined once at the end.
 *
 * It used to remove each block in place, lowering the whole string again for every one, and
 * search again in what was left, which was quadratic twice over, and after a removal a marker's
 * backward search ran on into the text before it, so a marker in plain text after a run of
 * `<div>` blocks removed every one of them, a wrapper of the whole email included. Its answer is
 * the old one on every block Apple Mail writes, and where no `<div` comes before the first marker
 * it stops, as before. A marker whose nearest `<div` closed before it is in no block and is passed
 * over, as is a marker after a removal with no `<div` of its own since.
 */
export function stripAppleRichLinkPreviews(html: string): string {
  const lower = asciiLowercase(html)
  const kept: string[] = []
  let keptStart = 0
  // No later marker's block can open before here.
  let floor = 0
  let searchStart = 0
  // A `<div` was found before `floor`, so a marker with no `<div` since is in no block.
  let passedADiv = false

  while (searchStart < html.length) {
    const marker = lower.indexOf(RICH_LINK_MARKER, searchStart)
    if (marker === -1) break

    // The nearest `<div` wholly between `floor` and the marker, searched in that range only.
    const before = lower.slice(floor, marker).lastIndexOf('<div')
    if (before === -1) {
      // No `<div` anywhere before the first marker ends the pass, as it always did.
      if (!passedADiv) break
      floor = marker
      searchStart = marker + RICH_LINK_MARKER.length
      continue
    }
    const divStart = floor + before
    const blockEnd = findMatchingClosingDiv(html, lower, divStart)
    if (blockEnd === null) break
    passedADiv = true

    if (blockEnd > marker) {
      kept.push(html.slice(keptStart, divStart))
      keptStart = blockEnd
      floor = blockEnd
      searchStart = blockEnd
    } else {
      // The nearest `<div` closed before the marker, so the marker is not in a block's opening
      // tag, where Apple Mail writes it. It is passed over; the next marker's search starts here.
      floor = marker
      searchStart = marker + RICH_LINK_MARKER.length
    }
  }

  if (kept.length === 0) return html
  kept.push(html.slice(keptStart))
  return kept.join('')
}

/**
 * Determines if HTML contains genuine rich content (newsletters, receipts)
 * vs personal-email signature cruft.
 */
export function hasGenuineRichContent(html: string): boolean {
  const htmlForAnalysis = stripAppleRichLinkPreviews(html)
  const lowercased = htmlForAnalysis.toLowerCase()

  // Always rich: video/iframe/embed/object.
  if (
    lowercased.includes('<video') ||
    lowercased.includes('<iframe') ||
    lowercased.includes('<object') ||
    lowercased.includes('<embed')
  ) {
    return true
  }

  // Always rich: semantic HTML5 elements.
  if (
    lowercased.includes('<article') ||
    lowercased.includes('<section') ||
    lowercased.includes('<header') ||
    lowercased.includes('<footer') ||
    lowercased.includes('<nav')
  ) {
    return true
  }

  const { imgCount, tableCount, cidCount, linkCount } = countHtmlElements(lowercased)

  const hasNewsletterIndicators =
    lowercased.includes('unsubscribe') ||
    lowercased.includes('view in browser') ||
    lowercased.includes('email preferences') ||
    lowercased.includes('privacy policy') ||
    lowercased.includes('manage preferences') ||
    lowercased.includes('update your preferences')

  if (
    imgCount === 0 &&
    tableCount === 0 &&
    cidCount === 0 &&
    isSimpleDivWrappedText(htmlForAnalysis, lowercased)
  ) {
    const textContent = approximateTextContent(htmlForAnalysis)
    return isLikelyTransactionalOrMarketingContent(
      lowercased,
      textContent,
      linkCount,
      hasNewsletterIndicators,
    )
  }

  const textContent = approximateTextContent(htmlForAnalysis)

  const hasBackgroundImages =
    lowercased.includes('background-image') ||
    lowercased.includes('background:url') ||
    lowercased.includes('background: url')

  const hasButtonElements =
    lowercased.includes('class="button') ||
    lowercased.includes("class='button") ||
    lowercased.includes('role="button') ||
    lowercased.includes('class="btn') ||
    lowercased.includes('class="cta')

  const hasTransactionalSignals = isLikelyTransactionalOrMarketingContent(
    lowercased,
    textContent,
    linkCount,
    hasNewsletterIndicators,
  )

  const isLikelySignatureOnly =
    imgCount <= 10 &&
    tableCount <= 5 &&
    cidCount <= 10 &&
    !hasBackgroundImages &&
    !hasButtonElements

  if (isLikelySignatureOnly) {
    if (hasNewsletterIndicators && textContent.length > 200) {
      return true
    }

    if (linkCount > 15) {
      return true
    }

    if (tableCount >= 2 && textContent.length > 200) {
      return true
    }

    if (tableCount >= 1 && hasTransactionalSignals) {
      return true
    }

    return false
  }

  const totalElements = imgCount + tableCount + cidCount
  const charsPerElement =
    totalElements > 0 ? Math.floor(textContent.length / totalElements) : textContent.length

  if (charsPerElement < 50 && textContent.length < 500) {
    if (
      tableCount >= 6 &&
      (hasButtonElements || hasNewsletterIndicators || hasTransactionalSignals)
    ) {
      return true
    }

    if (linkCount > 15 && textContent.length > 300) {
      return true
    }
    return false
  }

  if (hasNewsletterIndicators && totalElements > 5) {
    return true
  }

  if ((hasBackgroundImages || hasButtonElements) && textContent.length > 300) {
    return true
  }

  let score = 0

  score += Math.min(imgCount * 2, 20)
  score += Math.min(tableCount * 3, 30)
  score += Math.min(linkCount, 20)
  if (cidCount > 0) score += 5

  if (hasBackgroundImages) score += 15
  if (hasButtonElements) score += 10
  if (hasNewsletterIndicators) score += 25

  if (textContent.length > 200) score += 10
  if (textContent.length > 500) score += 10

  if (charsPerElement < 40 && textContent.length < 400) score -= 10

  return score >= 40
}
