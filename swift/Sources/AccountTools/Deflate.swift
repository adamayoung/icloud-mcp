import CZlib
import Foundation

/// Raw deflate, without a zlib or gzip header, as Node's `deflateRawSync` and `inflateRawSync` do it.
enum Deflate {
    enum Failure: Error {
        case notDeflate
        case tooLarge
        case zlib(Int32)
    }

    private static let windowBits = -MAX_WBITS

    static func compress(_ data: Data) throws -> Data {
        var stream = z_stream()
        let started = deflateInit2_(
            &stream, Z_BEST_COMPRESSION, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size))
        guard started == Z_OK else { throw Failure.zlib(started) }
        defer { deflateEnd(&stream) }

        let size = Int(deflateBound(&stream, uLong(data.count)))
        let (status, output) = run(&stream, data, outputSize: size) { deflate(&$0, Z_FINISH) }
        guard status == Z_STREAM_END else { throw Failure.zlib(status) }
        return output
    }

    /// Refuses anything that inflates to more than `limit` bytes, without inflating past it.
    static func decompress(_ data: Data, limit: Int) throws -> Data {
        var stream = z_stream()
        let started = inflateInit2_(
            &stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard started == Z_OK else { throw Failure.zlib(started) }
        defer { inflateEnd(&stream) }

        // One byte more than allowed, to tell a full buffer from a finished one.
        let (status, output) = run(&stream, data, outputSize: limit + 1) { inflate(&$0, Z_FINISH) }
        guard output.count <= limit else { throw Failure.tooLarge }
        guard status == Z_STREAM_END else { throw Failure.notDeflate }
        return output
    }

    private static func run(
        _ stream: inout z_stream, _ data: Data, outputSize: Int, _ step: (inout z_stream) -> Int32
    ) -> (status: Int32, output: Data) {
        var input = [UInt8](data)
        var output = [UInt8](repeating: 0, count: outputSize)
        let status = input.withUnsafeMutableBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                stream.next_in = input.baseAddress
                stream.avail_in = uInt(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = uInt(output.count)
                return step(&stream)
            }
        }
        return (status, Data(output.prefix(outputSize - Int(stream.avail_out))))
    }
}
