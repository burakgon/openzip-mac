#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// The helper leaves an archive to 7-Zip when it is anything but plain: encrypted, in a
/// method other than store and deflate, in pieces, with data in front of it, with names
/// that are unsafe or that two programs could read in two ways, with links that 7-Zip
/// treats specially, or with headers that disagree. 7-Zip then does what it always did,
/// and the result is the same as before.
struct NotHandled: Error {
    let reason: String

    init(_ reason: String) {
        self.reason = reason
    }
}

/// One entry of the central directory, checked.
struct ZipEntry {
    enum Kind { case file, directory, link }

    var kind: Kind
    /// The path as UTF-8, without the slash that marks a folder.
    var path: [UInt8]
    /// The name exactly as it is in the headers.
    var rawName: [UInt8]
    var method: UInt16
    var flags: UInt16
    var crc: UInt32
    var packedSize: UInt64
    var size: UInt64
    var headerOffset: UInt64
    /// Where the next local header, or the central directory, starts: the data of this
    /// entry has to end before it.
    var limit: UInt64 = 0
    var host: UInt8
    var attributes: UInt32
    var modified: FileTime
    var accessed: FileTime?

    var display: String { String(bytes: path) }

    /// The permissions to give what is extracted, as 7-Zip gives them; nil to leave those
    /// the file was made with.
    var mode: UInt32? {
        switch host {
        case ZipFormat.hostUnix:
            let mode = attributes >> 16
            switch kind {
            case .directory:
                return Platform.type(of: mode) == Platform.directoryType ? (mode | 0o700) & Platform.permissionMask : nil
            case .file:
                return Platform.type(of: mode) == Platform.regularType ? mode & Platform.permissionMask : nil
            case .link:
                return nil
            }
        case ZipFormat.hostFAT, ZipFormat.hostNTFS:
            // Only the read-only attribute of Windows means something here.
            guard kind == .file, attributes & ZipFormat.readOnlyAttribute != 0 else { return nil }
            return 0o666 & ~0o222 & Platform.permissionMask
        default:
            return nil
        }
    }
}

/// An archive that is open, with its entries.
struct ZipArchive {
    let descriptor: Int32
    let size: UInt64
    var entries: [ZipEntry] = []
    var centralOffset: UInt64 = 0

    static func open(_ path: String) throws -> ZipArchive {
        let descriptor = openForReading(path)
        guard descriptor >= 0 else { throw NotHandled("cannot open") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, Platform.type(of: Platform.mode(info)) == Platform.regularType else {
            close(descriptor)
            throw NotHandled("not a file")
        }
        var archive = ZipArchive(descriptor: descriptor, size: UInt64(max(0, info.st_size)))
        do {
            try archive.readDirectory(archiveTime: Platform.modificationTime(info))
        } catch {
            close(descriptor)
            throw error
        }
        return archive
    }

    func read(at offset: UInt64, count: Int) -> [UInt8]? {
        guard count >= 0, offset <= size, UInt64(count) <= size - offset else { return nil }
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let read = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + done, count - done, off_t(offset + UInt64(done))) }
            if read > 0 {
                done += read
            } else if read < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return buffer
    }

    // MARK: The end of the archive

    private mutating func readDirectory(archiveTime: FileTime) throws {
        guard size >= UInt64(ZipFormat.endRecordSize) else { throw NotHandled("too small") }
        let tailSize = Int(min(size, UInt64(ZipFormat.endRecordSize + 0xFFFF)))
        let tailStart = size - UInt64(tailSize)
        guard let tail = read(at: tailStart, count: tailSize) else { throw NotHandled("cannot read") }

        // The record at the end: the last one whose comment reaches exactly to the end.
        // If an earlier one does too, the archive can be read in two ways.
        var found: [Int] = []
        // 7-Zip takes the last signature it comes to, looking back from the end, whatever
        // follows it. One in the comment of the record makes it read another archive: from
        // its local headers, one after the other, which can be other entries.
        var last: Int?
        var position = tail.count - ZipFormat.endRecordSize
        while position >= 0 {
            if RecordReader.u32(tail, at: position) == ZipFormat.endRecord {
                if last == nil { last = position }
                if let comment = RecordReader.u16(tail, at: position + 20),
                   position + ZipFormat.endRecordSize + Int(comment) == tail.count {
                    found.append(position)
                }
            }
            position -= 1
        }
        guard found.count == 1, let endPosition = found.first else { throw NotHandled(found.isEmpty ? "no end record" : "several end records") }
        guard endPosition == last else { throw NotHandled("an end record in the comment") }
        var end = RecordReader(tail, at: endPosition + 4)
        guard let disk = end.u16(), let centralDisk = end.u16(), let onDisk = end.u16(), let total = end.u16(),
              let centralSize32 = end.u32(), let centralOffset32 = end.u32()
        else { throw NotHandled("end record") }
        guard disk == 0, centralDisk == 0, onDisk == total else { throw NotHandled("several volumes") }
        let endOffset = tailStart + UInt64(endPosition)

        var count = UInt64(total)
        var centralSize = UInt64(centralSize32)
        var centralOffset = UInt64(centralOffset32)
        var centralEnd = endOffset
        let markers = total == UInt16.max || centralSize32 == UInt32.max || centralOffset32 == UInt32.max

        if endOffset >= UInt64(ZipFormat.zip64LocatorSize),
           let locator = read(at: endOffset - UInt64(ZipFormat.zip64LocatorSize), count: ZipFormat.zip64LocatorSize),
           RecordReader.u32(locator, at: 0) == ZipFormat.zip64Locator {
            var reader = RecordReader(locator, at: 4)
            guard let recordDisk = reader.u32(), let recordOffset = reader.u64(), let disks = reader.u32(),
                  recordDisk == 0, disks <= 1,
                  let head = read(at: recordOffset, count: ZipFormat.zip64EndRecordSize),
                  RecordReader.u32(head, at: 0) == ZipFormat.zip64EndRecord
            else { throw NotHandled("Zip64 end record") }
            var record = RecordReader(head, at: 4)
            guard let recordSize = record.u64(), recordSize >= 44, record.skip(4),
                  let disk64 = record.u32(), let centralDisk64 = record.u32(),
                  let onDisk64 = record.u64(), let total64 = record.u64(),
                  let size64 = record.u64(), let offset64 = record.u64(),
                  disk64 == 0, centralDisk64 == 0, onDisk64 == total64
            else { throw NotHandled("Zip64 end record") }
            // The record ends where the locator begins.
            let (recordLength, overflow) = recordSize.addingReportingOverflow(12)
            let (recordEnd, overflow2) = recordOffset.addingReportingOverflow(recordLength)
            guard !overflow, !overflow2, recordEnd == endOffset - UInt64(ZipFormat.zip64LocatorSize) else { throw NotHandled("Zip64 end record") }
            // What the old record says has to be the same, or the mark that says "see Zip64".
            guard total == UInt16.max || UInt64(total) == total64,
                  centralSize32 == UInt32.max || UInt64(centralSize32) == size64,
                  centralOffset32 == UInt32.max || UInt64(centralOffset32) == offset64
            else { throw NotHandled("end records disagree") }
            count = total64
            centralSize = size64
            centralOffset = offset64
            centralEnd = recordOffset
        } else if markers {
            throw NotHandled("Zip64 marks without Zip64 records")
        }

        // The directory ends where the records at the end begin. Anything else means data
        // in front of the archive, or a directory that is not where it says.
        let (directoryEnd, overflow) = centralOffset.addingReportingOverflow(centralSize)
        guard !overflow, directoryEnd == centralEnd else { throw NotHandled("directory is not where it says") }
        guard count > 0 else { throw NotHandled("empty") }
        guard count <= centralSize / UInt64(ZipFormat.centralHeaderSize), centralSize <= UInt64(Int.max) else { throw NotHandled("entry count") }
        guard let central = read(at: centralOffset, count: Int(centralSize)) else { throw NotHandled("cannot read the directory") }
        self.centralOffset = centralOffset

        var reader = RecordReader(central)
        var entries: [ZipEntry] = []
        entries.reserveCapacity(Int(count))
        for _ in 0..<count {
            entries.append(try Self.readEntry(&reader, archiveTime: archiveTime))
        }
        guard reader.remaining == 0 else { throw NotHandled("directory is longer than its entries") }

        // Every entry has its own place, the first at the start, each before the next.
        let order = entries.indices.sorted { entries[$0].headerOffset < entries[$1].headerOffset }
        guard entries[order[0]].headerOffset == 0 else { throw NotHandled("data in front of the first entry") }
        for (rank, index) in order.enumerated() {
            let limit = rank + 1 < order.count ? entries[order[rank + 1]].headerOffset : centralOffset
            guard limit > entries[index].headerOffset else { throw NotHandled("entries share their place") }
            // Its data has to fit in its place: the sizes of all of them stay those of a file.
            guard entries[index].packedSize < limit - entries[index].headerOffset else { throw NotHandled("data overlaps") }
            entries[index].limit = limit
        }
        self.entries = entries
    }

    // MARK: Entries

    private static func readEntry(_ reader: inout RecordReader, archiveTime: FileTime) throws -> ZipEntry {
        guard reader.u32() == ZipFormat.centralHeader,
              let madeBy = reader.u16(), reader.skip(2),
              let flags = reader.u16(), let method = reader.u16(),
              let dosTime = reader.u16(), let dosDate = reader.u16(),
              let crc = reader.u32(), let packed32 = reader.u32(), let size32 = reader.u32(),
              let nameLength = reader.u16(), let extraLength = reader.u16(), let commentLength = reader.u16(),
              let disk16 = reader.u16(), reader.skip(2), let attributes = reader.u32(), let offset32 = reader.u32(),
              let rawName = reader.take(Int(nameLength)), let extraBytes = reader.take(Int(extraLength)),
              reader.skip(Int(commentLength))
        else { throw NotHandled("central header") }

        if flags & (ZipFormat.encryptedFlag | ZipFormat.strongEncryptionFlag | ZipFormat.maskedHeadersFlag) != 0 {
            throw NotHandled("encrypted")
        }
        let known: UInt16 = (1 << 1) | (1 << 2) | ZipFormat.descriptorFlag | ZipFormat.utf8Flag
        guard flags & ~known == 0 else { throw NotHandled("flags") }
        guard method == ZipFormat.stored || method == ZipFormat.deflated else { throw NotHandled("method \(method)") }

        let extra = ExtraFields(extraBytes)
        var size = UInt64(size32)
        var packed = UInt64(packed32)
        var offset = UInt64(offset32)
        var disk = UInt32(disk16)
        if size32 == UInt32.max || packed32 == UInt32.max || offset32 == UInt32.max || disk16 == UInt16.max {
            guard let field = extra.first(ZipFormat.zip64Extra) else { throw NotHandled("Zip64 field missing") }
            var zip64 = RecordReader(field)
            if size32 == UInt32.max { guard let value = zip64.u64() else { throw NotHandled("Zip64 field") }; size = value }
            if packed32 == UInt32.max { guard let value = zip64.u64() else { throw NotHandled("Zip64 field") }; packed = value }
            if offset32 == UInt32.max { guard let value = zip64.u64() else { throw NotHandled("Zip64 field") }; offset = value }
            if disk16 == UInt16.max { guard let value = zip64.u32() else { throw NotHandled("Zip64 field") }; disk = value }
        }
        guard disk == 0 else { throw NotHandled("several volumes") }
        if method == ZipFormat.stored, packed != size { throw NotHandled("stored sizes differ") }
        // Deflate makes at most 1032 bytes of each one: a larger size is not this data's.
        if method == ZipFormat.deflated, size / 1032 > packed { throw NotHandled("size beyond what the data holds") }

        // The name, read as 7-Zip reads it.
        var name = rawName
        if flags & ZipFormat.utf8Flag == 0, let unicode = extra.first(ZipFormat.unicodePathExtra),
           unicode.count >= 5, unicode[0] <= 1,
           RecordReader.u32(unicode, at: 1) == Checksum.crc32(rawName) {
            let candidate = Array(unicode[5...])
            if !candidate.contains(0), String(validating: candidate, as: UTF8.self) != nil {
                name = candidate
            }
        }
        guard String(validating: name, as: UTF8.self) != nil else { throw NotHandled("name is not UTF-8") }
        guard !name.contains(where: { $0 < 0x20 || $0 == 0x5C || $0 == 0x7F }) else { throw NotHandled("name has control characters or backslashes") }

        let host = UInt8(madeBy >> 8)
        let tailSlash = name.last == 0x2F
        if tailSlash { name.removeLast() }
        let parts = name.split(separator: 0x2F, omittingEmptySubsequences: false)
        let dot: [UInt8] = [0x2E]
        let dots: [UInt8] = [0x2E, 0x2E]
        guard !name.isEmpty, parts.allSatisfy({ part in
            !part.isEmpty && part.count <= 255 && !part.elementsEqual(dot) && !part.elementsEqual(dots)
        }) else { throw NotHandled("unsafe or empty name") }
        // Longer than any path a Mac takes (PATH_MAX): 7-Zip reports it, and goes on.
        guard name.count < ZipFormat.longestPath else { throw NotHandled("name too long") }

        // What it is: a folder, a file or a link.
        var kind = ZipEntry.Kind.file
        let unixType = Platform.type(of: attributes >> 16)
        switch host {
        case ZipFormat.hostUnix:
            switch unixType {
            case Platform.directoryType: kind = .directory
            case Platform.linkType: kind = .link
            case Platform.regularType, 0: kind = .file
            default: throw NotHandled("special file")
            }
            if tailSlash { kind = .directory }
        case ZipFormat.hostFAT, 6, ZipFormat.hostNTFS, 14:
            if attributes & (ZipFormat.unixExtensionAttribute | ZipFormat.reparsePointAttribute) != 0 || unixType == Platform.linkType {
                throw NotHandled("attributes")
            }
            kind = tailSlash || attributes & ZipFormat.directoryAttribute != 0 ? .directory : .file
        case 1:
            throw NotHandled("Amiga")
        default:
            kind = tailSlash ? .directory : .file
        }
        switch kind {
        case .directory:
            guard size == 0 else { throw NotHandled("folder with data") }
        case .link:
            // 7-Zip makes a file of a link without a target, and of one longer than it reads.
            guard size > 0, size < 1024 else { throw NotHandled("link size") }
        case .file:
            break
        }

        // The times, as 7-Zip reads them from the central directory.
        var modified: FileTime?
        var accessed: FileTime?
        if let ntfs = extra.first(ZipFormat.ntfsExtra), let times = Self.ntfsTimes(ntfs) {
            guard let time = NtfsTime.decode(times.modified) else { throw NotHandled("zero time") }
            modified = time
            accessed = NtfsTime.decode(times.accessed)
        } else if let unix = extra.first(ZipFormat.unixTimeExtra) {
            // The first "UT" field decides, as with 7-Zip: without a time in it, the DOS one counts.
            if unix.count >= 5, unix[0] & 1 != 0, let seconds = RecordReader.u32(unix, at: 1) {
                modified = FileTime(seconds: Int(seconds))
            } else {
                modified = DosTime.decode(time: dosTime, date: dosDate, bias: DosTime.currentBias)
            }
        } else if extra.first(0x5855) != nil || extra.first(0x000D) != nil {
            // The fields of old Info-ZIP versions, which 7-Zip reads and the helper does not.
            throw NotHandled("old Unix field")
        } else {
            modified = DosTime.decode(time: dosTime, date: dosDate, bias: DosTime.currentBias)
        }

        return ZipEntry(
            kind: kind, path: name, rawName: rawName, method: method, flags: flags, crc: crc,
            packedSize: packed, size: size, headerOffset: offset, host: host, attributes: attributes,
            modified: modified ?? archiveTime, accessed: accessed
        )
    }

    /// The times of the NTFS field: the first block of times in it, as 7-Zip takes it.
    private static func ntfsTimes(_ data: [UInt8]) -> (modified: UInt64, accessed: UInt64)? {
        guard data.count >= 32 else { return nil }
        var reader = RecordReader(data, at: 4)
        while reader.remaining > 4 {
            guard let tag = reader.u16(), let length = reader.u16() else { return nil }
            let usable = min(Int(length), reader.remaining)
            if tag == 1, usable >= 24 {
                var times = RecordReader(data, at: reader.position)
                guard let modified = times.u64(), let accessed = times.u64() else { return nil }
                return (modified, accessed)
            }
            guard reader.skip(usable) else { return nil }
        }
        return nil
    }

    // MARK: Local headers

    /// Where the data of an entry starts, from its local header, which has to agree with
    /// the central one. Throws NotHandled when it does not.
    func dataOffset(of entry: ZipEntry, header: [UInt8]) throws -> UInt64 {
        var reader = RecordReader(header)
        guard reader.u32() == ZipFormat.localHeader, reader.skip(2),
              let flags = reader.u16(), let method = reader.u16(), reader.skip(4),
              let crc = reader.u32(), let packed32 = reader.u32(), let size32 = reader.u32(),
              let nameLength = reader.u16(), let extraLength = reader.u16()
        else { throw NotHandled("local header") }
        guard method == entry.method, flags & ZipFormat.encryptedFlag == 0, Int(nameLength) == entry.rawName.count else {
            throw NotHandled("local header differs")
        }
        guard Self.sameFlags(local: flags, central: entry.flags, method: method, name: entry.rawName) else {
            throw NotHandled("local flags differ")
        }
        guard header.count >= ZipFormat.localHeaderSize + Int(nameLength) + Int(extraLength) else { throw NotHandled("local header") }
        guard header[ZipFormat.localHeaderSize..<(ZipFormat.localHeaderSize + Int(nameLength))].elementsEqual(entry.rawName) else {
            throw NotHandled("local name differs")
        }
        if flags & ZipFormat.descriptorFlag == 0, entry.flags & ZipFormat.descriptorFlag == 0 {
            var size = UInt64(size32)
            var packed = UInt64(packed32)
            if size32 == UInt32.max || packed32 == UInt32.max {
                let start = ZipFormat.localHeaderSize + Int(nameLength)
                let extra = ExtraFields(Array(header[start..<(start + Int(extraLength))]))
                if let field = extra.first(ZipFormat.zip64Extra) {
                    var zip64 = RecordReader(field)
                    if size32 == UInt32.max { size = zip64.u64() ?? size }
                    if packed32 == UInt32.max { packed = zip64.u64() ?? packed }
                }
            }
            guard crc == entry.crc, size == entry.size, packed == entry.packedSize else { throw NotHandled("local sizes differ") }
        }
        let start = entry.headerOffset + UInt64(ZipFormat.localHeaderSize) + UInt64(nameLength) + UInt64(extraLength)
        let (end, overflow) = start.addingReportingOverflow(entry.packedSize)
        guard !overflow, end <= entry.limit else { throw NotHandled("data overlaps") }
        // Nothing between this entry and the next but its data descriptor, 12 to 24 bytes:
        // a program that reads the local headers one after the other finds no others.
        let gap = entry.limit - end
        guard flags & ZipFormat.descriptorFlag == 0 ? gap == 0 : [12, 16, 20, 24].contains(gap) else {
            throw NotHandled("data between the entries")
        }
        return start
    }

    /// Checks the local header of an entry whose data is not read, a folder's, as 7-Zip
    /// checks it before it makes the folder.
    func checkLocalHeader(of entry: ZipEntry) throws {
        guard let fixed = read(at: entry.headerOffset, count: ZipFormat.localHeaderSize),
              let nameLength = RecordReader.u16(fixed, at: 26), let extraLength = RecordReader.u16(fixed, at: 28),
              let header = read(at: entry.headerOffset, count: ZipFormat.localHeaderSize + Int(nameLength) + Int(extraLength))
        else { throw NotHandled("local header") }
        _ = try dataOffset(of: entry, header: header)
    }

    /// Whether the flags of a local header are those of the central one, as 7-Zip compares
    /// them. Where they are not, it takes the entry for a damaged one, and the first entry
    /// for a sign that the archive is to be read from its local headers. The flag of the
    /// data descriptor counts here too: 7-Zip reports a header error when it differs.
    static func sameFlags(local: UInt16, central: UInt16, method: UInt16, name: [UInt8]) -> Bool {
        // The two bits that say how hard deflate worked do not count, nor the highest one.
        var differ = (local ^ central) & (method == ZipFormat.deflated ? 0x7FF9 : 0x7FFF)
        // Nor the one that says the name is UTF-8, when it is ASCII or the central one has it.
        if differ & ZipFormat.utf8Flag != 0, name.allSatisfy({ $0 < 0x80 }) || central & ZipFormat.utf8Flag != 0 {
            differ &= ~ZipFormat.utf8Flag
        }
        return differ == 0
    }
}

private func openForReading(_ path: String) -> Int32 {
    open(path, O_RDONLY | O_CLOEXEC)
}
