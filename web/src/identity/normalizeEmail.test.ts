import { describe, expect, it } from 'vitest'
import corpusJson from '@fixtures/golden_message_corpus.json'
import {
  displayedName,
  extractAllEmails,
  extractDisplayName,
  extractEmail,
  isBetterDisplayName,
  isBetterDisplayNameForEmail,
  isEmailAddressShapedDisplayName,
  isGmailAddress,
  isHideMyEmailDisplayName,
  normalizeEmail,
  sanitizeDisplayName,
  shownDisplayName,
  stripWrappingQuotes,
} from './normalizeEmail'

describe('normalizeEmail', () => {
  const cases: Array<[raw: string, expected: string]> = [
    // trim + lowercase for everyone
    ['  Alice@Example.COM  ', 'alice@example.com'],
    ['alice@example.com', 'alice@example.com'],
    // gmail: dots stripped from local part
    ['j.o.h.n@gmail.com', 'john@gmail.com'],
    // gmail: '+tag' truncated
    ['john+newsletters@gmail.com', 'john@gmail.com'],
    // gmail: dots + plus + case together
    ['J.O.H.N+Tag.More@GMAIL.com', 'john@gmail.com'],
    // googlemail canonicalized to gmail.com
    ['john@googlemail.com', 'john@gmail.com'],
    ['J.ohn+x@GoogleMail.com', 'john@gmail.com'],
    // non-gmail domains: dots and plus are preserved (only trim/lowercase)
    ['j.o.h.n@example.com', 'j.o.h.n@example.com'],
    ['john+tag@example.com', 'john+tag@example.com'],
    ['First.Last+Tag@Company.ORG', 'first.last+tag@company.org'],
    // dots in the gmail DOMAIN are untouched; only the local part is stripped
    ['a.b@gmail.com.example.com', 'a.b@gmail.com.example.com'],
    // no @ at all: trim + lowercase only
    ['  NotAnEmail  ', 'notanemail'],
    // plus before dot removal interaction: dots stripped first, then truncate
    ['a.+b.c@gmail.com', 'a@gmail.com'],
  ]

  it.each(cases)('normalizeEmail(%j) -> %j', (raw, expected) => {
    expect(normalizeEmail(raw)).toBe(expected)
  })
})

describe('isGmailAddress', () => {
  it('matches gmail and googlemail domains case-insensitively', () => {
    expect(isGmailAddress('a@gmail.com')).toBe(true)
    expect(isGmailAddress('a@GoogleMail.com')).toBe(true)
    expect(isGmailAddress('a@example.com')).toBe(false)
  })
})

describe('extractEmail', () => {
  it('prefers the angle-bracket address', () => {
    expect(extractEmail('Alice Smith <alice@example.com>')).toBe('alice@example.com')
    expect(extractEmail('"Smith, Alice" <alice@example.com>')).toBe('alice@example.com')
  })

  it('ignores an unbalanced angle bracket in the display name', () => {
    // Revert-check: unquoted display-name brackets must not become part of
    // the address capture, or it returns "3 Jerry <tom@x.com".
    expect(extractEmail('Tom <3 Jerry <tom@x.com>')).toBe('tom@x.com')
  })

  it.each([
    '"a<b"@example.com',
    '"a>b"@example.com',
    '"a<b>c"@example.com',
    '"a@<b>"@example.com',
    String.raw`"a\"<b"@example.com`,
    String.raw`"a\\<b"@example.com`,
    String.raw`"a\<b\>"@example.com`,
  ])('preserves angle brackets and escapes inside a quoted local part: %s', (email) => {
    expect(extractEmail(`Display <${email}>`)).toBe(email)
    expect(extractEmail(`Tom <3 Jerry <${email}>`)).toBe(email)
  })

  it('falls back to a bare address', () => {
    expect(extractEmail('alice@example.com')).toBe('alice@example.com')
    expect(extractEmail('Alice alice@example.com')).toBe('alice@example.com')
    expect(extractEmail('alice@example.com (Alice)')).toBe('alice@example.com')
  })

  it('returns null when nothing matches', () => {
    expect(extractEmail('not an email')).toBeNull()
    expect(extractEmail('')).toBeNull()
  })
})

// Port of EmailNormalizerTests' quoted-name cases (architecture review
// gap-mime-decoding-i18n#2). Revert-check: reading the first `<…@…>` anywhere
// again in `extractEmail` (`firstAddressAnywhere`) fails the rows whose forged
// address comes first; turning off the scanner's quote, comment,
// angle-comment or escape rules in `scanMailbox` fails the rows that need
// each; reading step 2 from the unblanked token fails `(boss@corp.example)
// x@attacker.example`.
describe('extractEmail skips quoted names and comments', () => {
  it.each([
    ['quoted name holding another address', '"Boss <boss@corp.example>" <x@attacker.example>'],
    ['quoted name holding the own address', '"Me <me@gmail.com>" <x@attacker.example>'],
    ['comment holding another address', '(Boss <boss@corp.example>) <x@attacker.example>'],
    ['nested comment', '(a (Boss <boss@corp.example>) b) <x@attacker.example>'],
    [
      'escaped quote inside the name',
      String.raw`"Boss \" <boss@corp.example>" <x@attacker.example>`,
    ],
    [
      'escaped paren inside a comment',
      String.raw`(Boss \) <boss@corp.example>) <x@attacker.example>`,
    ],
    ['comma inside a comment', '(<boss@corp.example>, x) <x@attacker.example>'],
    ['quote that never closes', '"Boss <boss@corp.example> <x@attacker.example>'],
    ['comment that never closes', '(Boss <boss@corp.example> <x@attacker.example>'],
    ['address before a quote that never closes', '<x@attacker.example> "Boss <boss@corp.example>'],
    ['bare address after a quoted address', '"Boss boss@corp.example" x@attacker.example'],
    ['a quote followed by a combining mark', '"́Boss <boss@corp.example>" <x@attacker.example>'],
    ['comment after the angle-addr', '"Boss" <x@attacker.example> (<boss@corp.example>)'],
    ['quoted string after the angle-addr', '<x@attacker.example> "<boss@corp.example>"'],
    ['comment inside the angle-addr', '<x@attacker.example (><me@gmail.com>)>'],
    ['comment opening the angle-addr', '<(><me@gmail.com>)x@attacker.example>'],
    ['backslash outside quotes', String.raw`x\"<me@gmail.com>" <x@attacker.example>`],
    ['bare address in a comment', '(boss@corp.example) x@attacker.example'],
  ])('reads the mailbox address past a %s', (_name, value) => {
    expect(extractEmail(value)).toBe('x@attacker.example')
  })

  // Revert-check, each in `scanMailbox`: returning the first or the last
  // complete angle-addr in place of 'ambiguous' fails one of the two orders;
  // returning 'ambiguous' for an abandoned address only beside a complete one
  // fails `<me@gmail.com <x@attacker.example (>`; leaving an unclosed
  // angle-addr's text to step 2 fails `Me <me@gmail.com
  // (<x@attacker.example>`; blanking with a space fails `me@corp.com(x)…` and
  // `me@corp.com"x"…`; letting step 3 read past an `@` fails the
  // `(<me@gmail.com>` rows; reading on to the next token after an unreadable
  // one in `firstMailbox` fails `"x"@attacker.example, <me@gmail.com>`;
  // letting step 3 run on a header of more than one token fails the
  // parseEmailAddresses case in mime/address.test.ts; dropping 'phraseLiteral' fails
  // `x@[me@gmail.com]`; dropping the `.` checks in `bareAddress` fails the
  // obsolete-syntax rows; dropping its ambiguity fails `me@gmail.com
  // x@attacker.example`; blanking an angle-addr whose `@` the pattern cannot
  // read without counting it fails the `<x@[…>…]>` rows. The NFD row pins
  // parity with Swift.
  it.each([
    'Boss <boss@corp.example> <x@attacker.example>',
    '<x@attacker.example> <me@gmail.com>',
    '<x@attacker.example <me@gmail.com>>',
    '<x@[><me@gmail.com>]>',
    '<me@gmail.com"> <x@attacker.example>',
    '<me@gmail.com(> <x@attacker.example>',
    '<me@gmail.com[> <x@attacker.example>',
    'Me <me@gmail.com (<x@attacker.example>',
    '<me@gmail.com <x@attacker.example (>',
    'me@corp.com(x).attacker.example',
    'me@corp.com"x".attacker.example',
    'x@attacker.xn--p1ai (<me@gmail.com>',
    '"x"@attacker.example (<me@gmail.com>',
    '<\u00e9@x.com> <e\u0301@x.com>',
    '"x"@attacker.example, (<me@gmail.com>',
    '"x"@attacker.example, <me@gmail.com>',
    'x@attacker.xn--p1ai, (<me@gmail.com>',
    'x@[1.2.3.4], "Kevin <me@gmail.com>',
    'x@[me@gmail.com]',
    'x@[foo, me@gmail.com]',
    'me@gmail.com.(x)attacker.example',
    'me@gmail.com .attacker.example',
    'me@gmail.com. attacker.example',
    'me@gmail.com\r\n .attacker.example',
    'x. me@gmail.com',
    'me@gmail.com x@attacker.example',
    '<x@[1.2.3.4>]>, me@gmail.com',
    '<x@[a>b]> me@gmail.com',
    '<x@[a>b]> <me@gmail.com>',
  ])('reads no address from the ambiguous or literal %s', (value) => {
    expect(extractEmail(value)).toBeNull()
  })

  it('reads one address written twice, and a domain literal', () => {
    expect(extractEmail('Ann <a@x.com> <A@x.com>')).toBe('a@x.com')
    expect(extractEmail('<ops@[192.168.0.1]>')).toBe('ops@[192.168.0.1]')
    expect(extractEmail('<ops@[(]>')).toBe('ops@[(]')
    expect(extractEmail('Name <a@b.com')).toBe('a@b.com')
    expect(extractEmail('a@b.com.')).toBe('a@b.com')
    expect(extractEmail('[EXTERNAL] John <j@x.com>')).toBe('j@x.com')
    expect(extractDisplayName('[EXTERNAL] John <j@x.com>')).toBe('[EXTERNAL] John')
  })

  it('keeps the embedded address in the display name, where it is hidden', () => {
    const value = '"Boss <boss@corp.example>" <x@attacker.example>'
    const name = extractDisplayName(value)
    expect(name).toBe('Boss <boss@corp.example>')
    expect(isEmailAddressShapedDisplayName(name ?? '')).toBe(true)
  })

  // Revert-check: letting step 3 of `mailboxAddress` read a token whose
  // quotes all close reads boss@corp.example first.
  it('reads no address that sits only inside a closed quote', () => {
    expect(extractEmail('"John Doe <john@x.com>"')).toBeNull()
    expect(extractEmail('"<boss@corp.example>", <x@attacker.example>')).toBe('x@attacker.example')
  })

  // Revert-check: reading only the first token with an address in
  // `firstMailbox` gives `Inc` and `Jane?=`.
  it('keeps the part of a name before a comma no one quoted', () => {
    const value = 'The River Club of NY, Inc <events@example.com>'
    expect(extractDisplayName(value)).toBe('The River Club of NY, Inc')
    expect(extractEmail(value)).toBe('events@example.com')
    expect(extractDisplayName('=?utf-8?Q?Doe,Jane?= <jane@example.com>')).toBe('Doe,Jane')
  })

  it('reads the first mailbox of a list', () => {
    expect(extractEmail('"A <a@x.com>" <b@x.com>, <c@x.com>')).toBe('b@x.com')
    expect(extractEmail('words, Carol <carol@x.com>')).toBe('carol@x.com')
  })

  it('still treats a name that embeds an address as address-shaped', () => {
    expect(isEmailAddressShapedDisplayName('Acme (support@acme.com)')).toBe(true)
    expect(isEmailAddressShapedDisplayName('Boss <boss@corp.example>')).toBe(true)
  })
})

describe('extractAllEmails', () => {
  it('splits comma-separated recipients', () => {
    expect(extractAllEmails('A <a@x.com>, b@y.com, "C" <c@z.org>')).toEqual([
      'a@x.com',
      'b@y.com',
      'c@z.org',
    ])
  })
})

describe('extractDisplayName', () => {
  it('handles "Name" <a@b>', () => {
    expect(extractDisplayName('"Alice Smith" <alice@example.com>')).toBe('Alice Smith')
    expect(extractDisplayName('Alice Smith <alice@example.com>')).toBe('Alice Smith')
    expect(extractDisplayName('<alice@example.com>')).toBeNull()
  })

  it('handles a@b (Name)', () => {
    expect(extractDisplayName('alice@example.com (Alice Smith)')).toBe('Alice Smith')
    expect(extractDisplayName('alice@example.com ()')).toBeNull()
  })

  it('handles Name a@b', () => {
    expect(extractDisplayName('Alice Smith alice@example.com')).toBe('Alice Smith')
    expect(extractDisplayName('alice@example.com')).toBeNull()
  })

  it('returns null with no address present', () => {
    expect(extractDisplayName('just some words')).toBeNull()
  })

  it('returns null for a name that is only quotes', () => {
    // The emptiness check used to run before the quotes were removed, so
    // `"" <a@b>` gave an empty-string name where iOS gives none.
    // Revert-check: restoring the old `name === '' ? null : name.replaceAll(...)`
    // order in `extractDisplayName` fails this test.
    expect(extractDisplayName('"" <alice@example.com>')).toBeNull()
  })

  // Ported from EmailNormalizerTests' RFC 2047 cases (iOS issue #149).
  // Revert-check: dropping the `decodeRfc2047` call in `sanitizeDisplayName`
  // fails every case but the malformed one.
  describe('RFC 2047 encoded names', () => {
    it.each([
      ['a base64 name', '=?utf-8?B?SsO2cmcgTcO8bGxlcg==?= <jorg@example.com>', 'Jörg Müller'],
      ['a Q-encoded name', '=?utf-8?q?Jos=C3=A9_Garc=C3=ADa?= <jose@example.com>', 'José García'],
      [
        'a quoted encoded name',
        '"=?utf-8?Q?Costco_Wholesale?=" <news@costco.example.com>',
        'Costco Wholesale',
      ],
      // "=?utf-8?B?IkFjbWUsIEluYyI=?=" decodes to "\"Acme, Inc\"" — the
      // quotes only appear after decoding and must still be stripped.
      [
        'a name decoding to a quoted phrase',
        '=?utf-8?B?IkFjbWUsIEluYyI=?= <hello@acme.example.com>',
        'Acme, Inc',
      ],
      // Multibyte character split across adjacent encoded words.
      [
        'a name split across encoded words',
        '=?UTF-8?B?ww==?= =?UTF-8?B?iW1pbGll?= <emilie@example.com>',
        'Émilie',
      ],
      ['a comment name', 'jose@example.com (=?utf-8?B?Sm9zw6k=?=)', 'José'],
      [
        'a malformed word, kept verbatim',
        '=?utf-8?B?!!!notbase64!!!?= <x@example.com>',
        '=?utf-8?B?!!!notbase64!!!?=',
      ],
    ])('decodes %s', (_label, header, expected) => {
      expect(extractDisplayName(header)).toBe(expected)
    })
  })

  // Outlook and Exchange wrap a recipient's name in single quotes, bare or
  // inside the quoted string, and sanitizing kept them, so titles showed
  // `'Jacob Laycock'`. Each header form the extractor parses is covered.
  describe('Outlook quote-wrapped names', () => {
    const email = 'jacob.laycock@studs.com'

    // Revert-check: dropping the `stripWrappingQuotes` call in
    // `sanitizeDisplayName` fails this test.
    it.each([
      `'Jacob Laycock' <${email}>`,
      `"'Jacob Laycock'" <${email}>`,
      `"‘Jacob Laycock’" <${email}>`,
      `“Jacob Laycock” <${email}>`,
      `"' Jacob Laycock '" <${email}>`,
      `${email} ('Jacob Laycock')`,
      `'Jacob Laycock' ${email}`,
    ])('peels the quotes from %s', (header) => {
      expect(extractDisplayName(header)).toBe('Jacob Laycock')
    })

    // Revert-check: dropping the `stripWrappingQuotes` call in
    // `sanitizeDisplayName` fails this test.
    it("yields the bare address for Outlook's nameless recipient, and no name for only quotes", () => {
      expect(extractDisplayName(`"'${email}'" <${email}>`)).toBe(email)
      expect(extractDisplayName(`"''" <${email}>`)).toBeNull()
      expect(extractDisplayName("'Patrick O'Brien' <pobrien@example.com>")).toBe("Patrick O'Brien")
    })

    // A name that becomes quote-wrapped only once decoded is peeled too:
    // decoding runs before quote-stripping.
    // Revert-check: peeling before `decodeRfc2047` in `sanitizeDisplayName`
    // fails this test, and so does dropping its `stripWrappingQuotes` call.
    it.each([
      `=?utf-8?B?J0phY29iIExheWNvY2sn?= <${email}>`,
      `=?utf-8?Q?=27Jacob_Laycock=27?= <${email}>`,
    ])('peels quotes that appear only after decoding %s', (header) => {
      expect(extractDisplayName(header)).toBe('Jacob Laycock')
    })

    // HONEST SCOPE: passes without the peel too. It fails if the peel
    // over-matches: a quote inside a name, or one that does not wrap the
    // whole name (Google Groups' relay form), is part of the name.
    it.each([
      ["Patrick O'Brien <pobrien@example.com>", "Patrick O'Brien"],
      ["'Til Tuesday <band@example.com>", "'Til Tuesday"],
      [
        `"'Jacob Laycock' via Studs Team" <studs-team@googlegroups.com>`,
        "'Jacob Laycock' via Studs Team",
      ],
    ])('keeps a quote that does not wrap the whole name: %s', (header, expected) => {
      expect(extractDisplayName(header)).toBe(expected)
    })
  })
})

describe('stripWrappingQuotes', () => {
  it('peels every layer of every recognized pair, trimming between layers', () => {
    expect(stripWrappingQuotes("  'Jake'  ")).toBe('Jake')
    expect(stripWrappingQuotes('"‘ «Jake» ’"')).toBe('Jake')
    expect(stripWrappingQuotes('“Jake”')).toBe('Jake')
    expect(stripWrappingQuotes("''")).toBe('')
  })

  it('only trims a value whose quotes do not wrap it', () => {
    expect(stripWrappingQuotes(" O'Brien ")).toBe("O'Brien")
    expect(stripWrappingQuotes("'Til Tuesday")).toBe("'Til Tuesday")
    expect(stripWrappingQuotes("'")).toBe("'")
    // Mismatched pair: a typographic opener with an ASCII closer.
    expect(stripWrappingQuotes("‘Jake'")).toBe("‘Jake'")
  })
})

describe('isBetterDisplayName', () => {
  it('empty/missing new name is never better', () => {
    expect(isBetterDisplayName('', 'Alice')).toBe(false)
    expect(isBetterDisplayName(null, 'Alice')).toBe(false)
  })

  it('anything beats an empty existing name', () => {
    expect(isBetterDisplayName('Alice', '')).toBe(true)
    expect(isBetterDisplayName('Alice', null)).toBe(true)
  })

  it('more parts win; equal parts fall back to length', () => {
    expect(isBetterDisplayName('Alice Smith', 'Alice')).toBe(true)
    expect(isBetterDisplayName('Alice', 'Alice Smith')).toBe(false)
    expect(isBetterDisplayName('Alexandra', 'Alice')).toBe(true)
    expect(isBetterDisplayName('Alice', 'Alice')).toBe(false)
  })
})

describe('isBetterDisplayNameForEmail', () => {
  it('replaces an address-derived name with a real one', () => {
    expect(isBetterDisplayNameForEmail('Alice Smith', 'Alice.smith', 'alice.smith@x.com')).toBe(
      true,
    )
  })

  it('keeps a real existing name against a shorter candidate', () => {
    expect(isBetterDisplayNameForEmail('Alice', 'Alice Smith', 'alice@x.com')).toBe(false)
  })

  // Parity with Swift EmailNormalizer.hasIntentionalCasing, which filters with
  // Character.isLetter: caseless-script letters (CJK etc.) COUNT as letters,
  // but are neither uppercase nor lowercase.
  describe('intentional-casing check on caseless scripts', () => {
    it('upgrades an address-derived CJK name whose recased variant adds an uppercase letter', () => {
      // Swift sees letters [汉, 字, X] (count 3) with an uppercase X after the
      // first letter -> intentional casing -> replace. A filter that only
      // keeps cased letters sees [X] alone and refuses the upgrade.
      expect(isBetterDisplayNameForEmail('汉字X', '汉字x', '汉字x@x.com')).toBe(true)
    })

    it('does not treat an all-caseless name as intentionally cased', () => {
      // 汉 and 字 satisfy `ch === ch.toUpperCase()`, so an uppercase check
      // missing the cased guard would call this ALL-CAPS and wrongly upgrade;
      // Swift's Character.isUppercase is false for both, and the candidate is
      // no better than the existing name (same parts, same length).
      expect(isBetterDisplayNameForEmail('汉_字', '汉-字', '汉.字@x.com')).toBe(false)
    })
  })

  // The rest of this block is ported from EmailNormalizerTests'
  // `isBetterDisplayName(_:than:forEmail:)` cases.
  it('replaces a single-part address-derived name', () => {
    expect(isBetterDisplayNameForEmail('Kevin', 'Kmthau', 'kmthau@example.com')).toBe(true)
  })

  it('keeps a more complete address-derived name', () => {
    expect(isBetterDisplayNameForEmail('John', 'John Doe', 'john.doe@example.com')).toBe(false)
  })

  it('prefers intentional header casing', () => {
    expect(
      isBetterDisplayNameForEmail('BONBONWHIMS', 'Bonbonwhims', 'bonbonwhims@example.com'),
    ).toBe(true)
  })

  describe('RFC 2047 encoded-word names', () => {
    // A garbled raw encoded-word persisted by an earlier build must lose to
    // any decoded candidate — even a "shorter" single-part one.
    // Revert-check: dropping the `containsEncodedWord` guard in
    // `isBetterDisplayNameForEmail` fails this test.
    it('lets a decoded name replace persisted encoded-word garbage', () => {
      expect(isBetterDisplayNameForEmail('José', '=?utf-8?B?Sm9zw6k=?=', 'jose@example.com')).toBe(
        true,
      )
    })

    // Revert-check: dropping the `containsEncodedWord` guard in
    // `isBetterDisplayNameForEmail` fails this test.
    it('never lets an encoded word replace a clean name', () => {
      expect(isBetterDisplayNameForEmail('=?utf-8?B?Sm9zw6k=?=', 'José', 'jose@example.com')).toBe(
        false,
      )
    })
  })

  // A To/Cc header written as `"jacob.laycock@studs.com" <jacob.laycock@studs.com>`
  // splits into more comparison parts than the address-derived "Jacob
  // Laycock", which is how it used to take the stored name.
  describe('address-shaped names', () => {
    const email = 'jacob.laycock@studs.com'

    // Revert-check: dropping the `isEmailAddressShapedDisplayName` guard in
    // `isBetterDisplayNameForEmail` fails this test.
    it('never lets an address replace the address-derived name', () => {
      expect(isBetterDisplayNameForEmail(email, 'Jacob Laycock', email)).toBe(false)
    })

    // Revert-check: dropping the `isEmailAddressShapedDisplayName` guard in
    // `isBetterDisplayNameForEmail` fails this test (the longer address beat
    // a one-word name of the same part count).
    it('never lets an address replace a one-word name', () => {
      expect(isBetterDisplayNameForEmail(email, 'Jake', email)).toBe(false)
    })

    // The other half of the rule, and what heals a row that already holds
    // the address: the next header that names the person replaces it.
    // Revert-check: dropping the `isEmailAddressShapedDisplayName` guard in
    // `isBetterDisplayNameForEmail` fails this test (a one-word name shorter
    // than the address never won it back).
    it('lets a name replace an address', () => {
      expect(isBetterDisplayNameForEmail('Jake', email, email)).toBe(true)
    })

    // The stored name must not depend on which header was processed last.
    // Revert-check: dropping the `isEmailAddressShapedDisplayName` guard in
    // `isBetterDisplayNameForEmail` fails this test (From-then-Cc order ended
    // on the address).
    it('does not flip a name to the address with header order', () => {
      expect(fold(email, ['Jacob Laycock', email])).toBe('Jacob Laycock')
      expect(fold(email, [email, 'Jacob Laycock'])).toBe('Jacob Laycock')
    })

    // HONEST SCOPE: passes without the guard too. It pins what the guard
    // leaves alone: an address-shaped name still fills an empty slot, so a
    // Person named only by such a header is stored exactly as before.
    it('still lets an address fill an empty name', () => {
      expect(isBetterDisplayNameForEmail(email, null, email)).toBe(true)
    })

    // The encoded-word guard runs first: a raw encoded-word on screen is
    // worse than an address, so a decoded address-shaped candidate still
    // replaces it.
    // Revert-check: moving the `isEmailAddressShapedDisplayName` guard above
    // the `containsEncodedWord` guard in `isBetterDisplayNameForEmail` fails
    // this test.
    it('still lets an address replace encoded-word garbage', () => {
      expect(
        isBetterDisplayNameForEmail('jose@example.com', '=?utf-8?B?Sm9zw6k=?=', 'jose@example.com'),
      ).toBe(true)
    })

    // Revert-check: dropping the `normalizeEmail(foldedTextWithoutSpacesAroundAt(folded)) === normalizeEmail(email)`
    // term in `isEmailAddressShapedDisplayName` fails this test (each spaced
    // address outranked the one-word name by length).
    it.each([
      ['ops @ intranet', 'Ops', 'ops@intranet'],
      ['ops @ [192.0.2.1]', 'Ops', 'ops@[192.0.2.1]'],
    ])('never lets own spaced address %s replace %s', (spaced, name, address) => {
      expect(isBetterDisplayNameForEmail(spaced, name, address)).toBe(false)
      expect(isBetterDisplayNameForEmail(name, spaced, address)).toBe(true)
    })

    // Revert-check: dropping `foldedTextHasAddressShape` from
    // `isEmailAddressShapedDisplayName` fails this test (another
    // participant's dotless address outranked the one-word name by length,
    // where only the participant's own was caught before).
    it.each([
      ['ops@intranet', 'Ops'],
      ['jose@correo.españa', 'José'],
      ['ops@[192.0.2.1]', 'Ops'],
    ])("never lets another participant's address %s replace %s", (address, name) => {
      expect(isBetterDisplayNameForEmail(address, name, 'admin@intranet')).toBe(false)
      expect(isBetterDisplayNameForEmail(name, address, 'admin@intranet')).toBe(true)
    })

    // A row stored before sanitizing peeled the quotes holds the quoted
    // address. The ranking peels a name before testing its shape, and the
    // shape test peels it again, so the address is caught twice.
    // Revert-check: dropping both the peel at the top of
    // `isBetterDisplayNameForEmail` (ranking the names as stored) and the
    // `stripWrappingQuotes` call in `isEmailAddressShapedDisplayName` fails
    // this test (the quoted spaced address outranked "Jake" and the
    // address-derived "Jacob Laycock" on comparison parts); either one alone
    // keeps it passing. The unspaced quoted address is caught with its quotes
    // on, now that any `local@domain` counts, so only the spaced one needs a
    // peel.
    it.each(['Jake', 'Jacob Laycock'])("never lets Outlook's 'addr' replace %s", (name) => {
      for (const quoted of [`'${email}'`, "'jacob.laycock @ studs.com'"]) {
        expect(isBetterDisplayNameForEmail(quoted, name, email), quoted).toBe(false)
        expect(isBetterDisplayNameForEmail(name, quoted, email), quoted).toBe(true)
      }
    })
  })

  describe('quote-wrapped stored names', () => {
    const email = 'jacob.laycock@studs.com'

    // Person rows stored before sanitizing peeled Outlook's quotes hold
    // `'Jacob Laycock'`. The same name without its quotes replaces it, so the
    // next header that names him heals the row, and never the reverse: for
    // jacob.laycock@ the quotes hid that `'Jacob Laycock'` restates the
    // address, so it replaced the derived "Jacob Laycock" at an equal part
    // count, which could never win back.
    // Revert-check: dropping the `unquotedNew === unquotedExisting`
    // comparison in `isBetterDisplayNameForEmail` fails this test (each pair
    // tied once peeled, so the quoted row stayed), and so does ranking the
    // names as stored instead of peeled.
    it.each(["'Jacob Laycock'", '‘Jacob Laycock’', "'Jake'", "''Jake Laycock''"])(
      'lets the unquoted form replace %s, never the reverse',
      (quoted) => {
        const unquoted = stripWrappingQuotes(quoted)
        expect(isBetterDisplayNameForEmail(unquoted, quoted, email)).toBe(true)
        expect(isBetterDisplayNameForEmail(quoted, unquoted, email)).toBe(false)
      },
    )

    it('lets fewer quote layers win, and ties spellings with as many quotes', () => {
      expect(isBetterDisplayNameForEmail("'Jake'", "''Jake''", email)).toBe(true)
      // Two spellings with as many quotes tie and keep the stored one.
      expect(isBetterDisplayNameForEmail("'Jake'", '‘Jake’', email)).toBe(false)
    })

    // A quote-wrapped name ranks as the name inside its quotes against any
    // other name: `'Jacob Laycock'` is address-derived for jacob.laycock@, so
    // the real "Jake Laycock" replaces it at an equal part count, and quotes
    // do not make `'Jake'` the longer one-word name.
    // Revert-check: ranking the names as stored instead of peeled below the
    // peel in `isBetterDisplayNameForEmail` fails this test (the quoted names
    // won the base ranking as the longer strings).
    it('ranks a quote-wrapped name as the name inside its quotes', () => {
      expect(isBetterDisplayNameForEmail('Jake Laycock', "'Jacob Laycock'", email)).toBe(true)
      expect(isBetterDisplayNameForEmail("'Jacob Laycock'", 'Jake Laycock', email)).toBe(false)
      expect(isBetterDisplayNameForEmail('Jacob', "'Jake'", email)).toBe(true)
      expect(isBetterDisplayNameForEmail("'Jake'", 'Jacob', email)).toBe(false)
    })
  })

  describe('never better in both directions', () => {
    const email = 'jacob.laycock@studs.com'

    // For jacob.laycock@ the real "Jake Laycock" replaced the address-derived
    // "Jacob Laycock" (two parts each), and "Jacob Laycock" won it back as
    // the longer name.
    // Revert-check: dropping the part-count guard from the derived-candidate
    // branch (`newIsDerived && !existingIsDerived`) of
    // `isBetterDisplayNameForEmail` fails this test.
    it('never lets an address-derived name replace a real name of equal part count', () => {
      expect(isBetterDisplayNameForEmail('Jacob Laycock', 'Jake Laycock', email)).toBe(false)
    })

    // HONEST SCOPE: passes without the guard too. It pins the direction the
    // guard kept: at an equal part count the real name wins.
    it('lets a real name replace an address-derived name of equal part count', () => {
      expect(isBetterDisplayNameForEmail('Jake Laycock', 'Jacob Laycock', email)).toBe(true)
    })

    // The converse of "replaces a single-part address-derived name".
    // Revert-check: dropping the part-count guard from the derived-candidate
    // branch of `isBetterDisplayNameForEmail` fails this test ("Kmthau" won
    // back as the longer one-word name).
    it('never lets a single-part address-derived name replace a real name', () => {
      expect(isBetterDisplayNameForEmail('Kmthau', 'Kevin', 'kmthau@example.com')).toBe(false)
    })

    // HONEST SCOPE: passes without the guard too. The guard covers only the
    // tie: a derived name with more parts still replaces a shorter real name,
    // the converse of "keeps a more complete address-derived name".
    it('still lets a fuller address-derived name replace a shorter real name', () => {
      expect(isBetterDisplayNameForEmail('John Doe', 'John', 'john.doe@example.com')).toBe(true)
    })

    // Revert-check: restoring `unquotedNew !== unquotedExisting &&
    // hasIntentionalCasing(unquotedNew)` in place of the
    // `newHasIntentionalCasing !== hasIntentionalCasing(unquotedExisting)`
    // comparison in `isBetterDisplayNameForEmail` fails this test (the
    // uncased name then won the base ranking on word count, while the cased
    // one won on casing).
    it('never lets an uncased derived name replace an intentionally cased one', () => {
      expect(isBetterDisplayNameForEmail('jacob laycock', 'Jacob.Laycock', email)).toBe(false)
    })

    // Revert-check: restoring `unquotedNew !== unquotedExisting &&
    // hasIntentionalCasing(unquotedNew)` in place of the intentional-casing
    // comparison in `isBetterDisplayNameForEmail` fails this test (both
    // variants have intentional casing, so each replaced the other).
    it('never lets two intentionally cased derived variants replace each other', () => {
      expect(isBetterDisplayNameForEmail('JACOB LAYCOCK', 'Jacob Laycock', email)).toBe(false)
      expect(isBetterDisplayNameForEmail('Jacob Laycock', 'JACOB LAYCOCK', email)).toBe(false)
    })

    // Revert-check: dropping the part-count guard from the derived-candidate
    // branch of `isBetterDisplayNameForEmail` fails this test (From-then-Cc
    // order ended on "Jacob Laycock").
    it('does not flip between a real and an address-derived name with header order', () => {
      expect(fold(email, ['Jake Laycock', 'Jacob Laycock'])).toBe('Jake Laycock')
      expect(fold(email, ['Jacob Laycock', 'Jake Laycock'])).toBe('Jake Laycock')
    })

    // A pair ranked better in both directions makes the stored name follow
    // header order. Ties (false both ways) are allowed: they keep the stored
    // name. The failure message lists every offending pair.
    // Revert-check: dropping the part-count guard from the derived-candidate
    // branch of `isBetterDisplayNameForEmail` fails this test (Jacob Laycock /
    // Jake Laycock, Kevin / Kmthau, ...), and so does restoring
    // `unquotedNew !== unquotedExisting && hasIntentionalCasing(unquotedNew)`
    // in place of the intentional-casing comparison (BONBONWHIMS /
    // BonBonWhims, Jacob Laycock / JACOB LAYCOCK, ...), and so does returning
    // true from the `unquotedNew === unquotedExisting` comparison for every
    // pair equal once peeled ('Jake' / Jake, ...). The quote-wrapped entries
    // pin that ranking the peeled names keeps the property.
    it('never ranks both names of a pair better', () => {
      const namesByEmail: Array<[email: string, names: string[]]> = [
        [
          'bonbonwhims@example.com',
          ['BONBONWHIMS', 'Bonbonwhims', 'bonbonwhims', 'BonBonWhims', 'Bon Bon Whims'],
        ],
        [
          'jacob.laycock@studs.com',
          [
            'Jacob Laycock',
            'Jake Laycock',
            'Jake',
            'Jacob',
            'J. Laycock',
            'Jacob R. Laycock',
            'JACOB LAYCOCK',
            'jacob laycock',
            'Jacob.Laycock',
            'jacob.laycock',
            'jacob.laycock@studs.com',
            "'jacob.laycock@studs.com'",
            '‘jacob.laycock@studs.com’',
            '=?utf-8?B?SmFrZQ==?=',
            "'Jacob Laycock'",
            '‘Jacob Laycock’',
            "''Jacob Laycock''",
            "'Jake Laycock'",
            "'Jake'",
          ],
        ],
        [
          'john.doe@example.com',
          ['John', 'John Doe', 'Jonathan Doe', 'Johnny', 'JOHN DOE', 'john_doe', 'Dr. John Doe'],
        ],
        [
          'kmthau@example.com',
          ['Kevin', 'Kmthau', 'kmthau', 'KMTHAU', 'Kevin Thau', 'Kev', "'Kevin'", "'Kmthau'"],
        ],
        [
          'mary-jane.smith@example.com',
          ['Mary-Jane Smith', 'Mary Jane Smith', 'MJ Smith', 'Mary Smith', 'MARY-JANE SMITH'],
        ],
        // Address-shaped only through the participant's own address.
        ['ops@intranet', ['Ops', 'OPS', 'Operations Team', 'ops@intranet']],
      ]

      const betterBothWays: string[] = []
      for (const [pairEmail, names] of namesByEmail) {
        names.forEach((first, index) => {
          for (const second of names.slice(index + 1)) {
            if (
              isBetterDisplayNameForEmail(first, second, pairEmail) &&
              isBetterDisplayNameForEmail(second, first, pairEmail)
            ) {
              betterBothWays.push(`${pairEmail}: "${first}" / "${second}"`)
            }
          }
        })
      }

      expect(betterBothWays).toEqual([])
    })
  })
})

describe('isEmailAddressShapedDisplayName', () => {
  it('recognizes addresses and rejects names', () => {
    expect(isEmailAddressShapedDisplayName('jacob.laycock@studs.com')).toBe(true)
    expect(isEmailAddressShapedDisplayName('Jacob (jacob.laycock@studs.com)')).toBe(true)
    expect(isEmailAddressShapedDisplayName('Jacob Laycock')).toBe(false)
    expect(isEmailAddressShapedDisplayName('@jacob')).toBe(false)
    expect(isEmailAddressShapedDisplayName('Jacob @ Studs')).toBe(false)
  })

  // The bare pattern needs a dotted domain ending in an ASCII label, so a
  // dotless, internationalized or domain-literal address used to count only
  // where it was the participant's own. Any `local@domain` written with no
  // space counts now, another participant's included.
  // Revert-check: dropping `foldedTextHasAddressShape` from
  // `isEmailAddressShapedDisplayName` fails this test.
  it('recognizes a dotless, internationalized or literal address on its own', () => {
    for (const address of [
      'ops@intranet',
      'jose@correo.españa',
      'ops@[192.0.2.1]',
      'security@chase.c\u043em',
    ]) {
      expect(isEmailAddressShapedDisplayName(address), address).toBe(true)
      expect(isEmailAddressShapedDisplayName(address, 'admin@intranet'), address).toBe(true)
    }
    expect(isEmailAddressShapedDisplayName('Ops', 'ops@intranet')).toBe(false)
  })

  // Revert-check: dropping the NFKC `normalize` in `addressShapeFolded` fails
  // this test.
  it('folds compatibility forms first', () => {
    for (const name of [
      'security\uff20chase.com',
      'security\ufe6bchase.com',
      '\uff53\uff45\uff43\uff20\uff43\uff48\uff41\uff53\uff45\uff0e\uff43\uff4f\uff4d',
    ]) {
      expect(isEmailAddressShapedDisplayName(name), name).toBe(true)
    }
  })

  // Revert-check: dropping the `\p{Cf}` removal in `addressShapeFolded` fails
  // this test (the zero-width space breaks the spaced domain's first label).
  it('drops format characters first', () => {
    expect(isEmailAddressShapedDisplayName('security @ chase\u200b.com')).toBe(true)
  })

  // A spaced @ counts only before a dotted domain whose last label is two or
  // more letters, in any script.
  // Revert-check: making `hasAddressShape` refuse a spaced @ fails this test;
  // dropping its `isHostShaped` check fails it too.
  it('reads a spaced @ as an address only before a dotted domain', () => {
    for (const name of [
      'security @ chase.com',
      'security@ chase.com',
      'security @chase.com',
      'security @ chase.c\u043em',
      'Sales  @  mail.acme.co.uk',
    ]) {
      expect(isEmailAddressShapedDisplayName(name), name).toBe(true)
    }
    for (const name of [
      'Jacob @ Studs',
      'Ann @ Acme',
      'Bob @ 3.30pm',
      'Ann @ .com',
      'Tom (@tom)',
    ]) {
      expect(isEmailAddressShapedDisplayName(name), name).toBe(false)
    }
  })

  // Review P1-1: an @ followed by a mark or a variation selector is still drawn
  // as an @. JS compares code points, so the port needs no change; this pins
  // the parity.
  it('reads an @ followed by a mark as an @', () => {
    for (const name of [
      'security@\u034fchase.com',
      'security@\ufe0fchase.com',
      'security@\u200b\u0301chase.com',
    ]) {
      expect(isEmailAddressShapedDisplayName(name), name).toBe(true)
    }
  })

  // Review P2-4.
  // Revert-check: removing the two `isPunctuationOrSymbol` trims in
  // `hasAddressShape` fails this test.
  it('keeps punctuation and symbols stuck to a spaced domain out of it', () => {
    for (const name of [
      'Chase \u201csecurity @ chase.com\u201d',
      '\u2039security @ chase.com\u203a',
      '\u300csecurity @ chase.com\u300d',
      'security @ chase.com\u2705',
      'security @ chase.com\u3002',
    ]) {
      expect(isEmailAddressShapedDisplayName(name), name).toBe(true)
    }
  })

  // Review P2-5.
  // Revert-check: folding ＠ to an unspaced @ in `addressShapeFolded` fails
  // this test.
  it('gives a full-width @ the dotted domain', () => {
    for (const name of ['田中＠営業部', 'イベント＠渋谷', 'ceo＠intranet', 'ceo\ufe6bintranet']) {
      expect(isEmailAddressShapedDisplayName(name), name).toBe(false)
    }
    expect(isEmailAddressShapedDisplayName('security＠chase.com')).toBe(true)
    expect(isEmailAddressShapedDisplayName('ops＠intranet', 'ops@intranet')).toBe(true)
  })

  // Review P3-11.
  // Revert-check: removing the punycode branch of `isTopLevelLabel` fails
  // this test.
  it('accepts a punycode last label after a spaced @', () => {
    expect(isEmailAddressShapedDisplayName('security @ example.xn--p1ai')).toBe(true)
    expect(isEmailAddressShapedDisplayName('security @ example.XN--P1AI')).toBe(true)
    expect(isEmailAddressShapedDisplayName('security @ example.xn--\u00e91')).toBe(false)
  })

  // Review P2-3: the spacing pass read each run again per space (8.9 s on web
  // over 32,000 spaces), each `@[` searched to the end for its `]`, and the
  // Swift-style trim's `[…]+$` was tried at every position of a run (0.46 s at
  // 32,000). A bound in time, generous for a loaded runner: linear, these take
  // milliseconds.
  // Revert-check: asking per whitespace scalar whether its run touches an @,
  // in `foldedTextWithoutSpacesAroundAt`, fails this test; so does an
  // unbounded `]` search in `domainLiteralEnd`, and an edge regex in
  // `trimSwiftWhitespaceAndNewlines`.
  it('stays linear over long runs of spaces or brackets', () => {
    const start = performance.now()
    isEmailAddressShapedDisplayName('@' + ' '.repeat(100_000) + 'x', 'a@b.com')
    isBetterDisplayNameForEmail('@' + ' '.repeat(100_000) + 'x', 'Jake', 'a@b.com')
    isEmailAddressShapedDisplayName('@['.repeat(100_000))
    expect(performance.now() - start).toBeLessThan(1_000)
  })

  // Review round 3 P2-1: a run of spaces that touches no @ was kept by
  // spreading it into `push`, and 125,000 spaces passed V8's argument limit: a
  // RangeError at ingest and in render, where Swift answers false.
  // Revert-check: putting back `kept.push(...scalars.slice(index, runEnd))` in
  // `foldedTextWithoutSpacesAroundAt` fails this test.
  it('takes a long run of spaces that touches no @', () => {
    const name = '@x' + ' '.repeat(200_000) + 'y'
    expect(isEmailAddressShapedDisplayName(name, 'a@b.com')).toBe(false)
    expect(isEmailAddressShapedDisplayName(name)).toBe(false)
  })

  // Revert-check: dropping the `normalizeEmail(foldedTextWithoutSpacesAroundAt(folded)) === normalizeEmail(email)`
  // term in `isEmailAddressShapedDisplayName` fails this test.
  it("recognizes the participant's own dotless address written with spaces", () => {
    for (const [name, address] of [
      ['ops @ intranet', 'ops@intranet'],
      ['OPS @ Intranet', 'ops@intranet'],
      ['ops @ [192.0.2.1]', 'ops@[192.0.2.1]'],
    ] as const) {
      expect(isEmailAddressShapedDisplayName(name), `precondition: ${name}`).toBe(false)
      expect(isEmailAddressShapedDisplayName(name, address), name).toBe(true)
    }
    // Another participant's spaced dotless address stays a name.
    expect(isEmailAddressShapedDisplayName('ops @ intranet', 'admin@intranet')).toBe(false)
  })

  // Outlook writes a recipient that has no name as
  // `"'jacob.laycock@studs.com'" <jacob.laycock@studs.com>`. Header
  // sanitizing used to strip only the double quotes, so names stored before
  // it peeled the single quotes still hold `'jacob.laycock@studs.com'`.
  // Revert-check: dropping the `stripWrappingQuotes` call in
  // `isEmailAddressShapedDisplayName` fails this test. An unspaced address is
  // caught with its quotes on too; the peel is what lets a quoted spaced
  // address end in its domain's letters rather than the quote.
  it("recognizes Outlook's single-quoted address", () => {
    expect(isEmailAddressShapedDisplayName("'jacob.laycock@studs.com'")).toBe(true)
    expect(isEmailAddressShapedDisplayName(" 'jacob.laycock@studs.com' ")).toBe(true)
    expect(isEmailAddressShapedDisplayName("'security @ chase.com'")).toBe(true)
    expect(isEmailAddressShapedDisplayName("'Jacob Laycock'")).toBe(false)
    expect(isEmailAddressShapedDisplayName("'Jacob @ Studs'")).toBe(false)
  })

  // The same peel covers every wrapping quote pair, and every layer of it.
  // Revert-check: narrowing `WRAPPING_QUOTE_PAIRS` to the ASCII single quote
  // fails this test, and so does peeling one layer only in
  // `stripWrappingQuotes`.
  it('recognizes a typographic or nested quoted address', () => {
    const email = 'jacob.laycock@studs.com'
    for (const quoted of [`‘${email}’`, `“${email}”`, `«${email}»`, `''${email}''`]) {
      expect(isEmailAddressShapedDisplayName(quoted), quoted).toBe(true)
      expect(isEmailAddressShapedDisplayName(quoted, email), quoted).toBe(true)
    }
    // An unspaced address is caught with its quotes on; the spaced form is
    // what needs every pair and every layer peeled.
    const spaced = 'security @ chase.com'
    for (const quoted of [`‘${spaced}’`, `“${spaced}”`, `«${spaced}»`, `''${spaced}''`]) {
      expect(isEmailAddressShapedDisplayName(quoted), quoted).toBe(true)
    }
    expect(isEmailAddressShapedDisplayName('‘Jacob Laycock’')).toBe(false)
  })

  // Revert-check: dropping the `stripWrappingQuotes` call in
  // `isEmailAddressShapedDisplayName` fails this test (the spaced rule leaves
  // a dotless domain to names, and the quotes broke the match with the
  // participant's own).
  it("recognizes the participant's own single-quoted dotless address", () => {
    expect(isEmailAddressShapedDisplayName("'ops @ intranet'"), 'precondition').toBe(false)
    expect(isEmailAddressShapedDisplayName("'ops @ intranet'", 'ops@intranet')).toBe(true)
  })
})

interface SanitizedDisplayNameCase {
  id: string
  input: string
  expected: string
  notes?: string
}

// Replays the golden corpus's `sanitizedDisplayNameCases`, which iOS replays
// in `GoldenCorpusReplayTests.testSanitizedDisplayNameCorpusReplay`.
// Revert-check: dropping `stripBidiControls` from `sanitizeDisplayName` fails
// the `bidi_` cases.
// Review P1-2.
// Revert-check: dropping `stripBidiControls` from `sanitizeDisplayName` fails
// this test.
describe('sanitizeDisplayName: bidi controls', () => {
  it('strips embeddings, overrides and isolates and keeps direction marks', () => {
    expect(sanitizeDisplayName('security\u202emoc.esahc@\u202c')).toBe('securitymoc.esahc@')
    expect(sanitizeDisplayName('Chase \u2067moc.esahc@\u2069ytiruces')).toBe(
      'Chase moc.esahc@ytiruces',
    )
    expect(sanitizeDisplayName('\u200f\u05e9\u05dc\u05d5\u05dd')).toBe(
      '\u200f\u05e9\u05dc\u05d5\u05dd',
    )
  })
})

// A name or title stored before `sanitizeDisplayName` stripped bidi controls
// can still hold them, so the views draw stored names through
// `displayedName`, and a derived title takes `shownDisplayName`'s, as iOS's
// resolver strips them (review round 3 P3-4).
// Revert-check: returning `stored` unchanged from `displayedName` fails this
// test.
describe('displayedName and shownDisplayName: stored bidi controls', () => {
  it('draws a stored name without them and keeps direction marks', () => {
    expect(displayedName('security\u202emoc.esahc@\u202c')).toBe('securitymoc.esahc@')
    expect(displayedName('\u200f\u05e9\u05dc\u05d5\u05dd')).toBe('\u200f\u05e9\u05dc\u05d5\u05dd')
    expect(shownDisplayName('Ann \u2067Lee\u2069', 'ann@example.com')).toBe('Ann Lee')
  })
})

describe('golden corpus: sanitizedDisplayNameCases', () => {
  const cases = (corpusJson as unknown as { sanitizedDisplayNameCases: SanitizedDisplayNameCase[] })
    .sanitizedDisplayNameCases

  it('has cases', () => {
    expect(cases.length).toBeGreaterThan(0)
  })

  it.each(cases.map((c) => [c.id, c] as const))('%s', (_id, scenario) => {
    expect(sanitizeDisplayName(scenario.input), scenario.notes).toBe(scenario.expected)
  })
})

interface AddressShapedDisplayNameCase {
  id: string
  displayName: string
  /** The participant's own address; null for the one-argument form. */
  email: string | null
  expected: boolean
  notes?: string
}

// Replays the golden corpus's `addressShapedDisplayNameCases`, which iOS
// replays in `GoldenCorpusReplayTests.testAddressShapedDisplayNameCorpusReplay`.
// Revert-check: dropping `foldedTextHasAddressShape` from
// `isEmailAddressShapedDisplayName` fails `dotless_domain`.
describe('golden corpus: addressShapedDisplayNameCases', () => {
  const cases = (
    corpusJson as unknown as { addressShapedDisplayNameCases: AddressShapedDisplayNameCase[] }
  ).addressShapedDisplayNameCases

  it('has cases', () => {
    expect(cases.length).toBeGreaterThan(0)
  })

  it.each(cases.map((c) => [c.id, c] as const))('%s', (_id, scenario) => {
    const shaped =
      scenario.email === null
        ? isEmailAddressShapedDisplayName(scenario.displayName)
        : isEmailAddressShapedDisplayName(scenario.displayName, scenario.email)
    expect(shaped, scenario.notes).toBe(scenario.expected)
  })
})

/** Folds header names into a stored name the way ingestion does, in order. */
function fold(email: string, candidates: string[]): string | null {
  return candidates.reduce<string | null>(
    (stored, candidate) =>
      isBetterDisplayNameForEmail(candidate, stored, email) ? candidate : stored,
    null,
  )
}

describe('isHideMyEmailDisplayName', () => {
  it('matches the placeholder in its variants', () => {
    expect(isHideMyEmailDisplayName('Hide My Email')).toBe(true)
    expect(isHideMyEmailDisplayName('hide-my-email')).toBe(true)
    expect(isHideMyEmailDisplayName('  hide_my_email ')).toBe(true)
    expect(isHideMyEmailDisplayName('Hide   My   Email')).toBe(true)
  })

  it('rejects real names and absent values', () => {
    expect(isHideMyEmailDisplayName('Alice')).toBe(false)
    expect(isHideMyEmailDisplayName('')).toBe(false)
    expect(isHideMyEmailDisplayName(null)).toBe(false)
    expect(isHideMyEmailDisplayName(undefined)).toBe(false)
  })
})
