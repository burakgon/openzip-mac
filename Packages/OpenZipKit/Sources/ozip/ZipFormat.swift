import CZlib
import Foundation

/// The records of a zip archive, as PKWARE's APPNOTE describes them: a local header in
/// front of every entry's data, a central directory with one header per entry after all
/// the data, and a record at the very end that says where that directory is. Archives
/// past the limits of 32 bits (4 GB, 65,535 entries) add Zip64 fields and records.
enum ZipFormat {
    static let localHeader: UInt32 = 0x0403_4B50
    static let centralHeader: UInt32 = 0x0201_4B50
    static let endRecord: UInt32 = 0x0605_4B50
    static let zip64EndRecord: UInt32 = 0x0606_4B50
    static let zip64Locator: UInt32 = 0x0706_4B50

    static let localHeaderSize = 30
    /// PATH_MAX of macOS: the longest path it takes, with the NUL at its end.
    static let longestPath = 1024
    static let centralHeaderSize = 46
    static let endRecordSize = 22
    static let zip64EndRecordSize = 56
    static let zip64LocatorSize = 20

    static let stored: UInt16 = 0
    static let deflated: UInt16 = 8

    /// General purpose flags.
    static let encryptedFlag: UInt16 = 1 << 0
    static let descriptorFlag: UInt16 = 1 << 3
    static let strongEncryptionFlag: UInt16 = 1 << 6
    static let utf8Flag: UInt16 = 1 << 11
    static let maskedHeadersFlag: UInt16 = 1 << 13

    /// Extra fields.
    static let zip64Extra: UInt16 = 0x0001
    static let ntfsExtra: UInt16 = 0x000A
    static let unixTimeExtra: UInt16 = 0x5455
    static let unicodePathExtra: UInt16 = 0x7075

    /// The systems in the high byte of "version made by".
    static let hostFAT: UInt8 = 0
    static let hostUnix: UInt8 = 3
    static let hostNTFS: UInt8 = 11

    /// What OpenZip says it is made by: Unix, and version 6.3 of the format, as 7-Zip says.
    static let madeBy: UInt16 = UInt16(hostUnix) << 8 | 63

    /// The highest 32-bit value means "see the Zip64 field".
    static let max32: UInt64 = 0xFFFF_FFFF
    static let max16: UInt64 = 0xFFFF

    /// Windows attributes, which zip keeps in the low bits of the external attributes.
    static let readOnlyAttribute: UInt32 = 0x01
    static let directoryAttribute: UInt32 = 0x10
    static let archiveAttribute: UInt32 = 0x20
    static let reparsePointAttribute: UInt32 = 0x400
    /// 7-Zip's mark that the high 16 bits hold Unix permissions.
    static let unixExtensionAttribute: UInt32 = 0x8000
}

// MARK: Bytes

/// Builds records, little-endian as zip has them.
struct RecordWriter {
    var bytes: [UInt8] = []

    init(capacity: Int = 64) {
        bytes.reserveCapacity(capacity)
    }

    mutating func u8(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func u16(_ value: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func u32(_ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) {
            bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }

    mutating func u64(_ value: UInt64) {
        for shift in stride(from: 0, to: 64, by: 8) {
            bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    mutating func append(_ other: [UInt8]) {
        bytes.append(contentsOf: other)
    }
}

/// Reads little-endian values out of bytes that came from an archive, which may say
/// anything: every read is checked against the end, and a read past it gives nil.
struct RecordReader {
    let bytes: [UInt8]
    var position: Int

    init(_ bytes: [UInt8], at position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    var remaining: Int { max(0, bytes.count - position) }

    mutating func u8() -> UInt8? {
        guard position >= 0, position < bytes.count else { return nil }
        defer { position += 1 }
        return bytes[position]
    }

    mutating func u16() -> UInt16? {
        guard position >= 0, remaining >= 2 else { return nil }
        defer { position += 2 }
        return UInt16(bytes[position]) | UInt16(bytes[position + 1]) << 8
    }

    mutating func u32() -> UInt32? {
        guard position >= 0, remaining >= 4 else { return nil }
        defer { position += 4 }
        var value: UInt32 = 0
        for index in 0..<4 { value |= UInt32(bytes[position + index]) << UInt32(8 * index) }
        return value
    }

    mutating func u64() -> UInt64? {
        guard position >= 0, remaining >= 8 else { return nil }
        defer { position += 8 }
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(bytes[position + index]) << UInt64(8 * index) }
        return value
    }

    mutating func take(_ count: Int) -> [UInt8]? {
        guard position >= 0, count >= 0, remaining >= count else { return nil }
        defer { position += count }
        return Array(bytes[position..<(position + count)])
    }

    mutating func skip(_ count: Int) -> Bool {
        guard position >= 0, count >= 0, remaining >= count else { return false }
        position += count
        return true
    }

    static func u16(_ bytes: [UInt8], at offset: Int) -> UInt16? {
        var reader = RecordReader(bytes, at: offset)
        return reader.u16()
    }

    static func u32(_ bytes: [UInt8], at offset: Int) -> UInt32? {
        var reader = RecordReader(bytes, at: offset)
        return reader.u32()
    }
}

/// The extra fields of a header: a list of (id, size, data) blocks.
struct ExtraFields {
    var blocks: [(id: UInt16, data: [UInt8])] = []

    /// Reads what can be read. Writers leave all sorts of padding at the end of the extra
    /// field; what does not form a block is ignored, as 7-Zip ignores it.
    init(_ bytes: [UInt8]) {
        var reader = RecordReader(bytes)
        while reader.remaining >= 4 {
            guard let id = reader.u16(), let size = reader.u16(), let data = reader.take(Int(size)) else { break }
            blocks.append((id, data))
        }
    }

    func first(_ id: UInt16) -> [UInt8]? {
        blocks.first { $0.id == id }?.data
    }
}

// MARK: Times

/// A point in time as the file system has it.
struct FileTime: Sendable, Equatable {
    var seconds: Int
    var nanoseconds: Int

    init(seconds: Int, nanoseconds: Int = 0) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    init(_ value: timespec) {
        seconds = Int(value.tv_sec)
        nanoseconds = Int(value.tv_nsec)
    }

    var timespecValue: timespec {
        timespec(tv_sec: time_t(seconds), tv_nsec: nanoseconds)
    }
}

/// MS-DOS dates: local time, in steps of two seconds, from 1980 to 2107. Every zip has
/// one, and some readers know nothing else.
enum DosTime {
    static let earliest: (time: UInt16, date: UInt16) = (0, 1 << 5 | 1)
    static let latest: (time: UInt16, date: UInt16) = (23 << 11 | 59 << 5 | 29, 127 << 9 | 12 << 5 | 31)

    /// The DOS time of a file time, as 7-Zip writes it: in local time with the offset from
    /// UTC that applies now, not the one of that date, and rounded up to the next even
    /// second, so that a file is never older in the archive than on disk.
    static func encode(_ time: FileTime) -> (time: UInt16, date: UInt16) {
        // 7-Zip counts in tenths of microseconds: a fraction smaller than one is none.
        let fraction = time.nanoseconds / 100 > 0 ? 1 : 0
        var seconds = time_t(time.seconds - currentBias + 1 + fraction)
        var parts = tm()
        guard gmtime_r(&seconds, &parts) != nil else { return earliest }
        let year = Int(parts.tm_year) + 1900
        if year < 1980 { return earliest }
        if year > 2107 { return latest }
        let date = (year - 1980) << 9 | Int(parts.tm_mon + 1) << 5 | Int(parts.tm_mday)
        let clock = Int(parts.tm_hour) << 11 | Int(parts.tm_min) << 5 | Int(parts.tm_sec) / 2
        return (UInt16(truncatingIfNeeded: clock), UInt16(truncatingIfNeeded: date))
    }

    /// The time a DOS date stands for, read the way 7-Zip reads it: as local time with
    /// the offset from UTC that applies now, not the one of that date. Nil for a date
    /// that 7-Zip does not take, and for zero, which is no date at all.
    static func decode(time: UInt16, date: UInt16, bias: Int) -> FileTime? {
        guard time != 0 || date != 0 else { return nil }
        let year = 1980 + Int(date >> 9)
        let month = Int((date >> 5) & 0x0F)
        let day = Int(date & 0x1F)
        let hour = Int(time >> 11)
        let minute = Int((time >> 5) & 0x3F)
        let second = Int(time & 0x1F) * 2
        guard (1...12).contains(month), (1...31).contains(day), hour <= 23, minute <= 59, second <= 59 else { return nil }
        // Days since 1970, counted as 7-Zip counts them: the 31st of any month is taken.
        let years = year - 1970
        var days = years * 365 + (years + 1) / 4 - (years + 69) / 100 + (years + 369) / 400
        let lengths = [31, isLeap(year) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        days += lengths.prefix(month - 1).reduce(0, +) + day - 1
        let local = ((days * 24 + hour) * 60 + minute) * 60 + second
        return FileTime(seconds: local + bias)
    }

    private static func isLeap(_ year: Int) -> Bool {
        year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    }

    /// What 7-Zip adds to a local time to make it UTC: computed once from the present.
    static let currentBias: Int = {
        var now = time(nil)
        var local = tm()
        var utc = tm()
        guard localtime_r(&now, &local) != nil, gmtime_r(&now, &utc) != nil else { return 0 }
        utc.tm_isdst = local.tm_isdst
        return Int(mktime(&utc)) - Int(now)
    }()
}

/// Windows file times: tenths of microseconds since 1601. 7-Zip writes and prefers them.
enum NtfsTime {
    private static let secondsTo1970: Int64 = 11_644_473_600
    private static let ticksPerSecond: Int64 = 10_000_000

    static func encode(_ time: FileTime) -> UInt64 {
        let seconds = Int64(time.seconds) + secondsTo1970
        guard seconds >= 0 else { return 0 }
        let (ticks, overflow) = seconds.multipliedReportingOverflow(by: ticksPerSecond)
        guard !overflow else { return 0 }
        return UInt64(ticks) + UInt64(max(0, min(999_999_999, time.nanoseconds)) / 100)
    }

    /// Zero is no time.
    static func decode(_ ticks: UInt64) -> FileTime? {
        guard ticks != 0 else { return nil }
        let seconds = Int64(ticks / UInt64(ticksPerSecond)) - secondsTo1970
        let nanoseconds = Int(ticks % UInt64(ticksPerSecond)) * 100
        return FileTime(seconds: Int(seconds), nanoseconds: nanoseconds)
    }
}

// MARK: Checksums

enum Checksum {
    static func crc32(_ crc: UInt32, _ bytes: UnsafeRawBufferPointer) -> UInt32 {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return crc }
        var result = uLong(crc)
        var offset = 0
        // zlib takes the length as 32 bits.
        while offset < bytes.count {
            let length = min(bytes.count - offset, 1 << 30)
            result = CZlib.crc32(result, (base + offset).assumingMemoryBound(to: Bytef.self), uInt(length))
            offset += length
        }
        return UInt32(truncatingIfNeeded: result)
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBytes { crc32(0, $0) }
    }

    /// The checksum of two pieces one after the other, from the checksums of each.
    static func combine(_ first: UInt32, _ second: UInt32, secondLength: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: crc32_combine(uLong(first), uLong(second), .init(secondLength)))
    }
}
