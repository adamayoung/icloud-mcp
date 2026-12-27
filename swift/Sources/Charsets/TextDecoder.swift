public import Foundation

/// Decodes text by the charset label a sender gave it, for mail bodies and text attachments.
///
/// It reads labels the way browsers and the TypeScript server do (https://encoding.spec.whatwg.org):
/// `iso-8859-1` and `us-ascii` mean windows-1252, `gb2312` means GB18030, and so on. The label is
/// sender data, so only the encodings listed here are ever looked up.
public enum TextDecoder {
    /// The bytes as text. It never fails: a missing or unknown label is read as UTF-8, and bytes
    /// that mean nothing in the charset become U+FFFD. A byte order mark is dropped.
    public static func decode(_ data: Data, charset: String?) -> String {
        switch CharsetLabel.encoding(for: charset) {
        case .utf8:
            let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
            return String(decoding: data.starts(with: mark) ? data.dropFirst(3) : data[...], as: UTF8.self)
        case .utf16(let bigEndian): return decodeUTF16(data, bigEndian: bigEndian)
        case .windows1252: return decodeWindows1252(data)
        case .system(let name): return SystemDecoder.decode(data, name: name)
        }
    }

    private static func decodeUTF16(_ data: Data, bigEndian: Bool) -> String {
        let bytes = [UInt8](data)
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2 + 1)
        for index in stride(from: 0, to: bytes.count - 1, by: 2) {
            let first = UInt16(bytes[index])
            let second = UInt16(bytes[index + 1])
            units.append(bigEndian ? first << 8 | second : second << 8 | first)
        }
        // Half a character at the end.
        if bytes.count % 2 == 1 { units.append(0xFFFD) }
        return String(decoding: units.first == 0xFEFF ? units[1...] : units[...], as: UTF16.self)
    }

    private static func decodeWindows1252(_ data: Data) -> String {
        String(
            decoding: data.lazy.map { byte in
                (0x80..<0xA0).contains(byte) ? windows1252[Int(byte) - 0x80] : UInt16(byte)
            }, as: UTF16.self)
    }

    /// 0x80 to 0x9F. The five bytes that windows-1252 leaves out stay control characters.
    private static let windows1252: [UInt16] = [
        0x20AC, 0x81, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, 0x2C6, 0x2030, 0x160, 0x2039, 0x152,
        0x8D, 0x17D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x2DC, 0x2122,
        0x161, 0x203A, 0x153, 0x9D, 0x17E, 0x178,
    ]
}
