public import Foundation

/// Base64 with the URL alphabet and no padding, as Node's `base64url` encoding writes and reads it.
public enum Base64URL {
    public static func encode(_ bytes: some Sequence<UInt8>) -> String {
        var text = Data(bytes).base64EncodedString()
        text.removeAll { $0 == "=" }
        return String(text.map { $0 == "+" ? "-" : $0 == "/" ? "_" : $0 })
    }

    /// The bytes of `text`, or nil when it holds a character outside the alphabet.
    ///
    /// Node reads as much as it can: a last group of two or three characters gives one or two
    /// bytes, their spare bits are ignored, and a single left-over character is dropped. Tokens
    /// the TypeScript server would open have to open here too, so this does the same.
    public static func decode(_ text: String) -> Data? {
        var out = Data(capacity: text.utf8.count * 3 / 4)
        var buffer: UInt32 = 0
        var held = 0
        for byte in text.utf8 {
            guard let value = value(of: byte) else { return nil }
            buffer = (buffer << 6) | UInt32(value)
            held += 1
            if held == 4 {
                out.append(UInt8(truncatingIfNeeded: buffer >> 16))
                out.append(UInt8(truncatingIfNeeded: buffer >> 8))
                out.append(UInt8(truncatingIfNeeded: buffer))
                buffer = 0
                held = 0
            }
        }
        if held == 3 {
            out.append(UInt8(truncatingIfNeeded: buffer >> 10))
            out.append(UInt8(truncatingIfNeeded: buffer >> 2))
        } else if held == 2 {
            out.append(UInt8(truncatingIfNeeded: buffer >> 4))
        }
        return out
    }

    private static func value(of byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): byte - UInt8(ascii: "A")
        case UInt8(ascii: "a")...UInt8(ascii: "z"): byte - UInt8(ascii: "a") + 26
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0") + 52
        case UInt8(ascii: "-"): 62
        case UInt8(ascii: "_"): 63
        default: nil
        }
    }
}
