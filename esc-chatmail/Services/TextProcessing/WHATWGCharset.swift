import Foundation

/// Reads bytes by a charset label as the WHATWG Encoding Standard reads it, which is what every
/// browser and the web app's `TextDecoder` do. CoreFoundation's IANA table reads several common
/// labels strictly where WHATWG reads the superset senders actually write, so a realistic
/// mislabel lost a whole body on iOS and read on web (architecture review 2026-11, the
/// gap-mime-decoding-i18n review): `shift_jis` with ① (87 40) is CF's strict Shift_JIS, where
/// WHATWG's is Windows-31J; `gb2312` with a GBK character, `euc-kr` with a UHC syllable, `big5`
/// with an HKSCS one, `windows-1252` with one of its five undefined bytes, and `iso-8859-1` with
/// 0x92 (an invisible C1 control in Latin-1, ’ in windows-1252) all differed.
///
/// So the families WHATWG folds are folded here: the Shift_JIS labels to cp932, gb2312 and gbk
/// to GB18030, big5 to Big5-HKSCS, euc-kr and ks_c_5601-1987 to cp949, and the Latin-1 and
/// ASCII labels to windows-1252, whose five undefined bytes read as the C1 controls WHATWG
/// gives them. Any other label is CoreFoundation's, as before. `RFC2047Decoder` (headers) and
/// `BodyCharsetDecoder` (bodies) both read labels through this, so a header and a body with the
/// same label agree, and for the families folded here both agree with web.
///
/// The other single-byte charsets still differ from WHATWG here, none worse than the lossy
/// UTF-8 a fetched body was read as before: windows-1256 (ک at 0x98), tis-620, iso-8859-11 and
/// windows-874, iso-8859-9's C1 range, iso-8859-8's LRM and RLM, iso-8859-7's €, the undefined
/// bytes of every windows-125x, koi8-r and koi8-u, iso-8859-13, and the `latin-1` and `latin9`
/// spellings. WHATWG's single-byte tables, generated from Node's `TextDecoder` and checked in,
/// would close them (a follow-up).
enum WHATWGCharset {
    /// `bytes` read as `label` (lowercased) is read by WHATWG, or nil where the label is unknown
    /// or the bytes are not valid in it.
    static func decode(_ bytes: Data, label: String) -> String? {
        if windows1252Labels.contains(label) {
            return windows1252(bytes)
        }
        guard let encoding = encoding(forLabel: label) else { return nil }
        return String(data: bytes, encoding: encoding)
    }

    /// The encoding of a lowercased label, folded as WHATWG folds it; nil for windows-1252's
    /// labels, which `decode` reads itself, and for a label nothing knows.
    static func encoding(forLabel label: String) -> String.Encoding? {
        if utf8Labels.contains(label) { return .utf8 }
        if shiftJISLabels.contains(label) { return .shiftJIS } // cp932: CF's own `shift_jis` is strict
        if gbkLabels.contains(label) { return coreFoundation(.GB_18030_2000) }
        if big5Labels.contains(label) { return coreFoundation(.big5_HKSCS_1999) }
        if eucKRLabels.contains(label) { return coreFoundation(.dosKorean) }
        // WHATWG's ISO-2022-JP reads the NEC row 13 characters (① at 2D21); CoreFoundation's own
        // `iso-2022-jp` reads 2D21 as U+3230, its ISO-2022-JP-1 as WHATWG does (measured). It is no
        // pure superset of CF's own: seven common symbols read in their Microsoft forms (213D
        // U+2014 as U+2015, 2141 〜 as ～, 2142 ‖ as ∥, 215D − as －, and 2171, 2172 and 224C, ¢ £ ¬,
        // as their full-width forms), 223 Apple-extension codes CF's own read are refused, and 422
        // are newly read (NEC row 13, IBM rows 89 to 92). All of that is what Node's `TextDecoder`
        // reads (the review compared every JIS X 0208 code, 8,836 of them), so it stays.
        if iso2022JPLabels.contains(label) { return coreFoundation(.ISO_2022_JP_1) }
        if windows1252Labels.contains(label) { return nil }
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(label as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    /// Whether `label` names UTF-8.
    static func isUTF8(_ label: String) -> Bool {
        utf8Labels.contains(label)
    }

    private static func coreFoundation(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }

    /// windows-1252 as WHATWG decodes it: every byte maps, 0x80 to 0x9F by the table below and
    /// the five bytes Microsoft left undefined (81, 8D, 8F, 90, 9D) to the C1 control of the same
    /// value. Foundation's `.windowsCP1252` refuses those five, which lost the whole body.
    private static func windows1252(_ bytes: Data) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        for byte in bytes {
            let value = (0x80...0x9F).contains(byte) ? windows1252C1Range[Int(byte) - 0x80] : UInt32(byte)
            if let scalar = Unicode.Scalar(value) { scalars.append(scalar) }
        }
        return String(scalars)
    }

    private static let windows1252C1Range: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178
    ]

    // The labels of each family, from the WHATWG Encoding Standard's table.
    private static let utf8Labels: Set<String> = [
        "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "utf-8", "utf8", "x-unicode20utf8"
    ]
    private static let windows1252Labels: Set<String> = [
        "ansi_x3.4-1968", "ascii", "cp1252", "cp819", "csisolatin1", "ibm819", "iso-8859-1",
        "iso-ir-100", "iso8859-1", "iso88591", "iso_8859-1", "iso_8859-1:1987", "l1", "latin1",
        "us-ascii", "windows-1252", "x-cp1252"
    ]
    private static let shiftJISLabels: Set<String> = [
        "csshiftjis", "ms932", "ms_kanji", "shift-jis", "shift_jis", "sjis", "windows-31j", "x-sjis"
    ]
    private static let gbkLabels: Set<String> = [
        "chinese", "csgb2312", "csiso58gb231280", "gb2312", "gb_2312", "gb_2312-80", "gbk",
        "iso-ir-58", "x-gbk", "gb18030"
    ]
    private static let big5Labels: Set<String> = ["big5", "big5-hkscs", "cn-big5", "csbig5", "x-x-big5"]
    private static let iso2022JPLabels: Set<String> = ["csiso2022jp", "iso-2022-jp"]
    private static let eucKRLabels: Set<String> = [
        "cseuckr", "csksc56011987", "euc-kr", "iso-ir-149", "korean", "ks_c_5601-1987",
        "ks_c_5601-1989", "ksc5601", "ksc_5601", "windows-949"
    ]
}
