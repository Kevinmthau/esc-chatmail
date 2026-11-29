// Port of esc-chatmail/Services/TextProcessing/EmailNormalizer+AddressShapedName.swift,
// rule for rule: whether a display name reads as an address, for
// `isEmailAddressShapedDisplayName`. The golden corpus's
// `addressShapedDisplayNameCases` pin both platforms.
//
// The bare-address pattern alone let four shapes through: `ceo@intranet` (no
// dot in the domain), `security@chase.cоm` (a Cyrillic о in the last label),
// `security＠chase.com` (the full-width ＠, U+FF20) and `security @ chase.com`
// (spaces around the @). So:
//
// - The name is folded first (`addressShapeFolded`): ＠ and ﹫ (U+FE6B, the
//   only other characters NFKC folds to @) become a spaced @, then NFKC turns
//   full-width letters and digits into ASCII, and format characters
//   (zero-width spaces and joiners, bidi controls) are dropped. The fold is
//   for this test alone; nothing shown or stored is folded.
// - Any `local@domain` with something on both sides of the @ and no space
//   between counts, whatever the domain is: dotless, internationalized, a
//   domain literal, or a last label in another script or a mix of scripts.
// - With a space on either side of the @, the name counts only where what
//   follows reads as a domain: two or more dot-separated labels of letters,
//   marks, digits and hyphens, in any script, the last of two or more letters
//   (or a punycode `xn--` label). Punctuation and symbols stuck to either end
//   of the domain are not part of it. So `security @ chase.com` and
//   `Chase “security @ chase.com”` are addresses, and `Jake @ Studs` and
//   `Ann @ Acme` stay names. Written with no space (`Ann@Acme`) it is hidden.
// - ＠ and ﹫ take the spaced rule's dotted domain: `田中＠営業部` stays a name,
//   `security＠chase.com` is caught, and `ceo＠intranet` shows (accepted).
//
// Code points, never UTF-16 units, as Swift reads Unicode scalars. Every pass
// is linear in the name: an earlier version took 8.9 s over `@`, 32,000
// spaces and `x`.

const FORMAT_CHARACTERS = /\p{Cf}/gu
const WHITESPACE = /^\p{White_Space}$/u
const LETTER_OR_MARK = /^[\p{L}\p{M}]$/u
const DECIMAL_DIGIT = /^\p{Nd}$/u
const PUNCTUATION_OR_SYMBOL = /^[\p{P}\p{S}]$/u
const ASCII_LETTER_DIGIT_OR_HYPHEN = /^[A-Za-z0-9-]$/

/** The two compatibility at signs, the only characters other than @ that NFKC folds to it. */
const COMPATIBILITY_AT_SIGNS = /[＠﹫]/g

/** What ends a local part or a domain besides whitespace. */
const ADDRESS_RUN_DELIMITERS = new Set(['@', '<', '>', '(', ')', '[', ']', ',', ';', ':', '"'])

/**
 * Whether `value` holds an @, ＠ or ﹫: what a name must hold before the
 * address-shape test is worth folding it for.
 */
export function mayBeAddressShaped(value: string): boolean {
  return /[@＠﹫]/.test(value)
}

/** `value` folded for the address-shape test: ＠ and ﹫ spaced into @, then NFKC, less `Cf`. */
export function addressShapeFolded(value: string): string {
  return value
    .replace(COMPATIBILITY_AT_SIGNS, ' @ ')
    .normalize('NFKC')
    .replace(FORMAT_CHARACTERS, '')
}

/** Whether folded text holds an `@` with a local part before it and a domain after it. */
export function foldedTextHasAddressShape(folded: string): boolean {
  const scalars = Array.from(folded)
  for (let index = 0; index < scalars.length; index += 1) {
    if (scalars[index] === '@' && hasAddressShape(index, scalars)) return true
  }
  return false
}

/**
 * Folded text with each run of whitespace that touches an `@` removed, for
 * comparing a spaced name with the participant's own address. One pass over
 * the runs.
 */
export function foldedTextWithoutSpacesAroundAt(folded: string): string {
  const scalars = Array.from(folded)
  const kept: string[] = []
  let index = 0
  while (index < scalars.length) {
    if (!isWhitespace(scalarAt(scalars, index))) {
      kept.push(scalarAt(scalars, index))
      index += 1
      continue
    }
    let runEnd = index
    while (runEnd < scalars.length && isWhitespace(scalarAt(scalars, runEnd))) runEnd += 1
    const touchesAt =
      (index > 0 && scalars[index - 1] === '@') ||
      (runEnd < scalars.length && scalars[runEnd] === '@')
    // Pushed one by one: spread, a long run passed V8's argument limit and threw
    // a RangeError (125,000 spaces in Node 24), at ingest and in render.
    if (!touchesAt) {
      for (let at = index; at < runEnd; at += 1) kept.push(scalarAt(scalars, at))
    }
    index = runEnd
  }
  return kept.join('')
}

function hasAddressShape(index: number, scalars: readonly string[]): boolean {
  let spaced = false

  let localEnd = index
  if (localEnd > 0 && isWhitespace(scalarAt(scalars, localEnd - 1))) {
    spaced = true
    while (localEnd > 0 && isWhitespace(scalarAt(scalars, localEnd - 1))) localEnd -= 1
  }
  let localStart = localEnd
  while (localStart > 0 && isAddressRunScalar(scalarAt(scalars, localStart - 1))) localStart -= 1

  let domainStart = index + 1
  if (domainStart < scalars.length && isWhitespace(scalarAt(scalars, domainStart))) {
    spaced = true
    while (domainStart < scalars.length && isWhitespace(scalarAt(scalars, domainStart))) {
      domainStart += 1
    }
  }
  let domainEnd = domainStart
  const literalEnd = spaced ? null : domainLiteralEnd(domainStart, scalars)
  if (literalEnd !== null) {
    // A domain literal (`ops@[192.0.2.1]`), whose brackets end a run anywhere else.
    domainEnd = literalEnd
  } else {
    while (domainEnd < scalars.length && isAddressRunScalar(scalarAt(scalars, domainEnd))) {
      domainEnd += 1
    }
    // With a spaced @, punctuation and symbols stuck to the domain are not part
    // of it. Unspaced, any domain counts, symbols included (`ceo@🏢`).
    if (spaced) {
      while (domainStart < domainEnd && isPunctuationOrSymbol(scalarAt(scalars, domainStart))) {
        domainStart += 1
      }
      while (domainEnd > domainStart && isPunctuationOrSymbol(scalarAt(scalars, domainEnd - 1))) {
        domainEnd -= 1
      }
    }
  }

  if (localStart >= localEnd || domainStart >= domainEnd) return false
  return !spaced || isHostShaped(scalars.slice(domainStart, domainEnd))
}

/**
 * The end of a domain literal opened at `start`: the `]` that closes it before
 * the run ends. The search stops where a run would (whitespace, `@`, another
 * `[`), so it is bounded by the run.
 */
function domainLiteralEnd(start: number, scalars: readonly string[]): number | null {
  if (scalars[start] !== '[') return null
  for (let index = start + 1; index < scalars.length; index += 1) {
    const scalar = scalarAt(scalars, index)
    if (scalar === ']') return index > start + 1 ? index + 1 : null
    if (isWhitespace(scalar) || scalar === '@' || scalar === '[') return null
  }
  return null
}

/**
 * Two or more dot-separated labels of letters, marks, digits and hyphens, the
 * last of two or more letters and marks or a punycode label.
 */
function isHostShaped(domain: readonly string[]): boolean {
  const labels: string[][] = [[]]
  for (const scalar of domain) {
    if (scalar === '.') labels.push([])
    else labels[labels.length - 1]?.push(scalar)
  }
  const last = labels[labels.length - 1] ?? []
  if (labels.length < 2 || !isTopLevelLabel(last)) return false
  return labels.every(
    (label) =>
      label.length > 0 &&
      label.every(
        (scalar) => isLetterOrMark(scalar) || DECIMAL_DIGIT.test(scalar) || scalar === '-',
      ),
  )
}

/** Two or more letters and marks, or `xn--` in either case and one or more ASCII letters, digits or hyphens. */
function isTopLevelLabel(label: readonly string[]): boolean {
  if (label.length > 4 && label.slice(0, 4).join('').toLowerCase() === 'xn--') {
    return label.slice(4).every((scalar) => ASCII_LETTER_DIGIT_OR_HYPHEN.test(scalar))
  }
  return label.length >= 2 && label.every(isLetterOrMark)
}

function scalarAt(scalars: readonly string[], index: number): string {
  return scalars[index] ?? ''
}

function isWhitespace(scalar: string): boolean {
  return WHITESPACE.test(scalar)
}

function isLetterOrMark(scalar: string): boolean {
  return LETTER_OR_MARK.test(scalar)
}

function isPunctuationOrSymbol(scalar: string): boolean {
  return PUNCTUATION_OR_SYMBOL.test(scalar)
}

function isAddressRunScalar(scalar: string): boolean {
  return scalar !== '' && !isWhitespace(scalar) && !ADDRESS_RUN_DELIMITERS.has(scalar)
}
