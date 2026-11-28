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
// - The name is folded first (`addressShapeFolded`): NFKC, which turns ＠ and
//   the small ﹫ (U+FE6B, the only other character that folds to @) into @ and
//   full-width letters and digits into ASCII, and format characters (zero-width
//   spaces and joiners, bidi marks) are dropped. The fold is for this test
//   alone; nothing shown or stored is folded.
// - Any `local@domain` with something on both sides of the @ and no space
//   between counts, whatever the domain is: dotless, internationalized, a
//   domain literal, or a last label in another script or a mix of scripts.
// - With a space on either side of the @, the name counts only where what
//   follows reads as a domain: two or more dot-separated labels of letters,
//   digits and hyphens, in any script, the last of two or more letters. So
//   `security @ chase.com` is an address, and `Jake @ Studs` and `Ann @ Acme`
//   stay names. Written with no space (`Ann@Acme`) it is hidden.
//
// Code points, never UTF-16 units, as Swift reads Unicode scalars.

const FORMAT_CHARACTERS = /\p{Cf}/gu
const WHITESPACE = /^\p{White_Space}$/u
const LETTER_OR_MARK = /^[\p{L}\p{M}]$/u
const DECIMAL_DIGIT = /^\p{Nd}$/u

/** What ends a local part or a domain besides whitespace. */
const ADDRESS_RUN_DELIMITERS = new Set(['@', '<', '>', '(', ')', '[', ']', ',', ';', ':', '"'])

/** Sentence punctuation left off the end of a domain (`write to ops@intranet.`). */
const TRAILING_DOMAIN_PUNCTUATION = new Set(['.', '!', '?'])

/** `value` folded for the address-shape test: NFKC, less format characters (`Cf`). */
export function addressShapeFolded(value: string): string {
  return value.normalize('NFKC').replace(FORMAT_CHARACTERS, '')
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
 * Folded text with the whitespace around each `@` removed, for comparing a
 * spaced name with the participant's own address.
 */
export function foldedTextWithoutSpacesAroundAt(folded: string): string {
  const scalars = Array.from(folded)
  return scalars
    .filter((scalar, index) => !(isWhitespace(scalar) && isWhitespaceRunTouchingAt(index, scalars)))
    .join('')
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
    while (domainStart < scalars.length && isWhitespace(scalarAt(scalars, domainStart)))
      domainStart += 1
  }
  let domainEnd = domainStart
  const close = scalars.indexOf(']', domainStart + 1)
  if (!spaced && scalars[domainStart] === '[' && close > domainStart + 1) {
    // A domain literal (`ops@[192.0.2.1]`), whose brackets end a run anywhere else.
    domainEnd = close + 1
  } else {
    while (domainEnd < scalars.length && isAddressRunScalar(scalarAt(scalars, domainEnd)))
      domainEnd += 1
    while (
      domainEnd > domainStart &&
      TRAILING_DOMAIN_PUNCTUATION.has(scalarAt(scalars, domainEnd - 1))
    ) {
      domainEnd -= 1
    }
  }

  if (localStart >= localEnd || domainStart >= domainEnd) return false
  return !spaced || isHostShaped(scalars.slice(domainStart, domainEnd))
}

/**
 * Two or more dot-separated labels of letters, marks, digits and hyphens, the
 * last of two or more letters and marks.
 */
function isHostShaped(domain: readonly string[]): boolean {
  const labels: string[][] = [[]]
  for (const scalar of domain) {
    if (scalar === '.') labels.push([])
    else labels[labels.length - 1]?.push(scalar)
  }
  const last = labels[labels.length - 1] ?? []
  if (labels.length < 2 || last.length < 2 || !last.every(isLetterOrMark)) return false
  return labels.every(
    (label) =>
      label.length > 0 &&
      label.every(
        (scalar) => isLetterOrMark(scalar) || DECIMAL_DIGIT.test(scalar) || scalar === '-',
      ),
  )
}

function isWhitespaceRunTouchingAt(index: number, scalars: readonly string[]): boolean {
  let before = index
  while (before > 0 && isWhitespace(scalarAt(scalars, before - 1))) before -= 1
  let after = index
  while (after < scalars.length && isWhitespace(scalarAt(scalars, after))) after += 1
  return (
    (before > 0 && scalars[before - 1] === '@') ||
    (after < scalars.length && scalars[after] === '@')
  )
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

function isAddressRunScalar(scalar: string): boolean {
  return scalar !== '' && !isWhitespace(scalar) && !ADDRESS_RUN_DELIMITERS.has(scalar)
}
