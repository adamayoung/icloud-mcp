/// What a charset label means.
enum CharsetLabel {
    enum Encoding: Equatable {
        case utf8
        case utf16(bigEndian: Bool)
        case windows1252
        /// Decoded by the system's converter, under this name.
        case system(String)
    }

    static func encoding(for label: String?) -> Encoding {
        guard let label else { return .utf8 }
        let name = label.lowercased().trimmingPrefix { $0.isWhitespace || $0 == "\"" || $0 == "'" }
            .prefix { !$0.isWhitespace && $0 != "\"" && $0 != "'" && $0 != ";" }
        return encodings[String(name)] ?? .utf8
    }

    /// Every converter that a label can ask for.
    static var systemNames: [String] { systemLabels.map(\.system) }

    private static let encodings: [String: Encoding] = {
        var table: [String: Encoding] = [
            "utf-16": .utf16(bigEndian: false), "utf-16le": .utf16(bigEndian: false),
            "ucs-2": .utf16(bigEndian: false), "unicode": .utf16(bigEndian: false),
            "iso-10646-ucs-2": .utf16(bigEndian: false), "utf-16be": .utf16(bigEndian: true),
        ]
        for name in [
            "windows-1252", "cp1252", "x-cp1252", "iso-8859-1", "iso8859-1", "iso88591", "iso_8859-1",
            "iso_8859-1:1987", "iso-ir-100", "latin1", "l1", "cp819", "ibm819", "csisolatin1", "ascii",
            "us-ascii", "ansi_x3.4-1968",
        ] { table[name] = .windows1252 }
        for (system, labels) in systemLabels {
            for label in labels.split(separator: " ") { table[String(label)] = .system(system) }
        }
        return table
    }()

    /// The converter's name for each encoding, and the labels that ask for it.
    private static let systemLabels: [(system: String, labels: String)] = [
        (
            "ISO-8859-2",
            "iso-8859-2 iso8859-2 iso88592 iso_8859-2 iso_8859-2:1987 iso-ir-101 latin2 l2 csisolatin2"
        ),
        (
            "ISO-8859-3",
            "iso-8859-3 iso8859-3 iso88593 iso_8859-3 iso_8859-3:1988 iso-ir-109 latin3 l3 csisolatin3"
        ),
        (
            "ISO-8859-4",
            "iso-8859-4 iso8859-4 iso88594 iso_8859-4 iso_8859-4:1988 iso-ir-110 latin4 l4 csisolatin4"
        ),
        (
            "ISO-8859-5",
            "iso-8859-5 iso8859-5 iso88595 iso_8859-5 iso_8859-5:1988 iso-ir-144 cyrillic csisolatincyrillic"
        ),
        (
            "ISO-8859-6",
            "iso-8859-6 iso8859-6 iso88596 iso_8859-6 iso_8859-6:1987 iso-8859-6-e iso-8859-6-i iso-ir-127 "
                + "arabic asmo-708 ecma-114 csisolatinarabic"
        ),
        (
            "ISO-8859-7",
            "iso-8859-7 iso8859-7 iso88597 iso_8859-7 iso_8859-7:1987 iso-ir-126 greek greek8 ecma-118 "
                + "elot_928 sun_eu_greek csisolatingreek"
        ),
        (
            "ISO-8859-8",
            "iso-8859-8 iso8859-8 iso88598 iso_8859-8 iso_8859-8:1988 iso-8859-8-e iso-8859-8-i iso-ir-138 "
                + "hebrew visual logical csisolatinhebrew"
        ),
        ("ISO-8859-10", "iso-8859-10 iso8859-10 iso885910 iso-ir-157 latin6 l6 csisolatin6"),
        ("ISO-8859-13", "iso-8859-13 iso8859-13 iso885913"),
        ("ISO-8859-14", "iso-8859-14 iso8859-14 iso885914"),
        ("ISO-8859-15", "iso-8859-15 iso8859-15 iso885915 iso_8859-15 l9 latin9 csisolatin9"),
        ("ISO-8859-16", "iso-8859-16"),
        ("CP866", "ibm866 cp866 866 csibm866"),
        ("KOI8-R", "koi8-r koi8 koi koi8_r cskoi8r"),
        ("KOI8-U", "koi8-u koi8-ru"),
        ("MACINTOSH", "macintosh mac x-mac-roman csmacintosh"),
        ("CP874", "windows-874 cp874 dos-874 tis-620 iso-8859-11 iso8859-11 iso885911"),
        ("CP1250", "windows-1250 cp1250 x-cp1250"),
        ("CP1251", "windows-1251 cp1251 x-cp1251"),
        ("CP1253", "windows-1253 cp1253 x-cp1253"),
        (
            "CP1254",
            "windows-1254 cp1254 x-cp1254 iso-8859-9 iso8859-9 iso88599 iso_8859-9 iso_8859-9:1989 "
                + "iso-ir-148 latin5 l5 csisolatin5"
        ),
        ("CP1255", "windows-1255 cp1255 x-cp1255"),
        ("CP1256", "windows-1256 cp1256 x-cp1256"),
        ("CP1257", "windows-1257 cp1257 x-cp1257"),
        ("CP1258", "windows-1258 cp1258 x-cp1258"),
        (
            "GB18030",
            "gb18030 gbk x-gbk cp936 gb2312 gb_2312 gb_2312-80 chinese csgb2312 csiso58gb231280 iso-ir-58"
        ),
        ("BIG5-HKSCS", "big5 big5-hkscs cn-big5 csbig5 x-x-big5"),
        ("EUC-JP-MS", "euc-jp x-euc-jp cseucpkdfmtjapanese"),
        ("ISO-2022-JP", "iso-2022-jp csiso2022jp"),
        ("CP932", "shift_jis shift-jis sjis x-sjis ms_kanji ms932 windows-31j csshiftjis"),
        (
            "CP949",
            "euc-kr ks_c_5601-1987 ks_c_5601-1989 ksc5601 ksc_5601 korean windows-949 cseuckr csksc56011987 "
                + "iso-ir-149"
        ),
    ]
}
