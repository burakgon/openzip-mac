import CZlib

/// Raw deflate, without the zlib or gzip wrapper: the method 8 of zip.
///
/// A file is compressed in parts that are compressed at the same time on several threads,
/// as pigz does it and as Bun does it: each part starts with the last 32 KiB of the one
/// before as its dictionary, so that it compresses almost as well as one stream would,
/// and ends on a byte boundary, so that the parts written one after the other are a single
/// valid stream. The last part ends the stream.
final class Deflater {
    private var stream = z_stream()
    private let ready: Bool

    init(level: Int32) {
        ready = deflateInit2_(&stream, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
    }

    deinit {
        if ready { deflateEnd(&stream) }
    }

    func compress(_ input: UnsafeRawBufferPointer, dictionary: UnsafeRawBufferPointer?, last: Bool) -> [UInt8]? {
        guard ready, deflateReset(&stream) == Z_OK else { return nil }
        if let dictionary, let base = dictionary.baseAddress, dictionary.count > 0 {
            guard deflateSetDictionary(&stream, base.assumingMemoryBound(to: Bytef.self), uInt(dictionary.count)) == Z_OK else { return nil }
        }
        // Enough for any input: what deflateBound gives, and room for the flush.
        let capacity = Int(deflateBound(&stream, uLong(input.count))) + 64
        var failed = false
        let output = [UInt8](unsafeUninitializedCapacity: capacity) { buffer, count in
            stream.next_in = input.baseAddress.map { UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: Bytef.self)) }
            stream.avail_in = uInt(input.count)
            stream.next_out = buffer.baseAddress
            stream.avail_out = uInt(capacity)
            let status = deflate(&stream, last ? Z_FINISH : Z_SYNC_FLUSH)
            let finished = last ? status == Z_STREAM_END : (status == Z_OK && stream.avail_in == 0 && stream.avail_out > 0)
            failed = !finished
            count = capacity - Int(stream.avail_out)
        }
        return failed ? nil : output
    }
}

extension Deflater {
    /// Whether this data is worth compressing: data that is compressed already (photos,
    /// video, archives) or random gets no smaller, and deflate would take its full time on
    /// it for nothing. A few pieces of it are compressed on their own; only when none of them
    /// gets 1% smaller is the data taken as one that does not shrink. Data that shrinks
    /// costs one piece more: under 2% of a part.
    func shrinks(_ data: UnsafeRawBufferPointer) -> Bool {
        let piece = Self.sampleSize
        guard data.count >= 16 * piece else { return true }
        for start in [0, data.count / 2 - piece / 2, data.count - piece] {
            let sample = UnsafeRawBufferPointer(rebasing: data[start..<start + piece])
            guard let packed = compress(sample, dictionary: nil, last: true) else { return true }
            if packed.count < piece - piece / 100 { return true }
        }
        return false
    }

    static let sampleSize = 16 * 1024

    /// The size of `count` bytes as deflate's stored blocks: 5 bytes before every 65,535.
    static func storedSize(_ count: Int) -> Int {
        count + 5 * max(1, (count + 65_534) / 65_535)
    }

    /// The headers of the stored blocks that carry `data` in a deflate stream, written with
    /// the data between them by `emit`. The stream is on a byte boundary before them, as
    /// the parts before end on one, and is again after them.
    static func storedBlocks(_ data: UnsafeRawBufferPointer, last: Bool, emit: (UnsafeRawBufferPointer) throws -> Void) rethrows {
        var offset = 0
        repeat {
            let count = min(65_535, data.count - offset)
            let final = last && offset + count == data.count
            let length = UInt16(count)
            let header: [UInt8] = [final ? 1 : 0, UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)]
            try header.withUnsafeBytes { try emit($0) }
            try emit(UnsafeRawBufferPointer(rebasing: data[offset..<offset + count]))
            offset += count
        } while offset < data.count
    }
}

/// Raw inflate, fed piece by piece.
final class Inflater {
    private var stream = z_stream()
    private let ready: Bool

    enum Status {
        /// More input, or more room for output, is needed.
        case working
        /// The stream is complete.
        case end
        /// What came in is not deflate.
        case broken
    }

    init() {
        ready = inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
    }

    deinit {
        if ready { inflateEnd(&stream) }
    }

    func reset() -> Bool {
        ready && inflateReset(&stream) == Z_OK
    }

    func inflate(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) -> (consumed: Int, produced: Int, status: Status) {
        guard ready else { return (0, 0, .broken) }
        stream.next_in = input.baseAddress.map { UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: Bytef.self)) }
        stream.avail_in = uInt(input.count)
        stream.next_out = output.baseAddress?.assumingMemoryBound(to: Bytef.self)
        stream.avail_out = uInt(output.count)
        let status = CZlib.inflate(&stream, Z_NO_FLUSH)
        let consumed = input.count - Int(stream.avail_in)
        let produced = output.count - Int(stream.avail_out)
        switch status {
        case Z_STREAM_END: return (consumed, produced, .end)
        case Z_OK, Z_BUF_ERROR: return (consumed, produced, .working)
        default: return (consumed, produced, .broken)
        }
    }
}
