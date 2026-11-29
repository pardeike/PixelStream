import Compression
import Foundation

/// The general-purpose compressor behind fresh pixel data. LZFSE ships with macOS and iOS.
enum Entropy {
    static func compress(_ input: [UInt8], algorithm: compression_algorithm = COMPRESSION_LZFSE) -> [UInt8]? {
        guard !input.isEmpty else { return nil }
        var output = [UInt8](repeating: 0, count: input.count)
        let written = output.withUnsafeMutableBufferPointer { out in
            input.withUnsafeBufferPointer { compression_encode_buffer(out.baseAddress!, out.count, $0.baseAddress!, $0.count, nil, algorithm) }
        }
        guard written > 0, written < input.count else { return nil }
        output.removeSubrange(written...)
        return output
    }

    static func decompress(_ input: ArraySlice<UInt8>, rawCount: Int, algorithm: compression_algorithm = COMPRESSION_LZFSE) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: rawCount)
        let written = output.withUnsafeMutableBufferPointer { out in
            input.withUnsafeBufferPointer { compression_decode_buffer(out.baseAddress!, out.count, $0.baseAddress!, $0.count, nil, algorithm) }
        }
        guard written == rawCount else { throw StreamError.codec("decompressed \(written) of \(rawCount) bytes") }
        return output
    }
}
