// Labels CoreFoundation reads that the WHATWG Encoding Standard does not
// name, mapped to the WHATWG label for the same encoding, so web reads them as
// iOS's WHATWGCharset does. Bodies (fetchedBody.ts) and headers
// (rfc2047Decoder.ts) both read labels through it.
const ALIASES: ReadonlyMap<string, string> = new Map([['cp932', 'shift_jis']])

/** `label` (lowercased) as the WHATWG label `TextDecoder` knows it by. */
export function whatwgLabel(label: string): string {
  return ALIASES.get(label) ?? label
}
