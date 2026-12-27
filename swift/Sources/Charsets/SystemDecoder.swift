import Foundation

#if canImport(Glibc)
    import Glibc

    /// glibc's iconv. Foundation on Linux doesn't know most of these encodings.
    enum SystemDecoder {
        static func isInstalled(_ name: String) -> Bool {
            guard let converter = iconv_open("UTF-8", name), converter != iconv_t(bitPattern: -1) else {
                return false
            }
            iconv_close(converter)
            return true
        }

        static func decode(_ data: Data, name: String) -> String {
            guard let converter = iconv_open("UTF-8", name), converter != iconv_t(bitPattern: -1) else {
                return String(decoding: data, as: UTF8.self)
            }
            defer { iconv_close(converter) }

            var input = [CChar](data.lazy.map { CChar(bitPattern: $0) })
            var output: [UInt8] = []
            output.reserveCapacity(input.count * 2)
            var buffer = [CChar](repeating: 0, count: 16 * 1024)

            /// Converts what fits in one buffer, or with no input writes out what the converter holds back.
            func convert(_ next: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, _ left: inout Int)
                -> CInt?
            {
                buffer.withUnsafeMutableBufferPointer { chunk in
                    var end = chunk.baseAddress
                    var room = chunk.count
                    let result = iconv(converter, next, &left, &end, &room)
                    let reason = errno
                    output.append(
                        contentsOf: chunk.prefix(chunk.count - room).lazy.map(UInt8.init(bitPattern:)))
                    return result == Int(bitPattern: UInt.max) ? reason : nil
                }
            }

            input.withUnsafeMutableBufferPointer { inputBuffer in
                var next = inputBuffer.baseAddress
                var left = inputBuffer.count
                while left > 0 {
                    // E2BIG only means the buffer is full.
                    guard let failure = convert(&next, &left), failure != E2BIG else { continue }
                    var none = 0
                    _ = convert(nil, &none)
                    output.append(contentsOf: "\u{FFFD}".utf8)
                    // Half a character at the end, or a byte that means nothing: skip that and go on.
                    if failure != EILSEQ { return }
                    next = next?.advanced(by: 1)
                    left -= 1
                }
                // Hebrew and Vietnamese letters wait for an accent that may follow.
                var none = 0
                _ = convert(nil, &none)
            }
            return String(decoding: output, as: UTF8.self)
        }
    }
#elseif canImport(Darwin)
    import CoreFoundation

    /// For development on a Mac. The server runs on Linux.
    enum SystemDecoder {
        static func isInstalled(_ name: String) -> Bool {
            CFStringConvertIANACharSetNameToEncoding(name as CFString) != kCFStringEncodingInvalidId
        }

        static func decode(_ data: Data, name: String) -> String {
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            guard encoding != kCFStringEncodingInvalidId else { return String(decoding: data, as: UTF8.self) }
            return String(
                data: data,
                encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
                ?? String(decoding: data, as: UTF8.self)
        }
    }
#endif
