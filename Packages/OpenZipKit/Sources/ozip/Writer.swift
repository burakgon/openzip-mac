#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// `ozip a`: writes a new zip archive of files and folders.
///
/// Files are read and compressed in parts of 1 MiB on as many threads as there are cores,
/// and written in order by one thread. What does not get smaller is stored as it is.
struct CreateOptions {
    var archive = ""
    /// The items to add, one path each, as the app lists them. A relative path keeps its
    /// path in the archive, an absolute one only its last part, as with 7-Zip.
    var sources: [String] = []
    /// 0 stores, 1 to 9 are the levels of deflate.
    var level: Int32 = 6
    var threads = Platform.processorCount
    /// Keep symbolic links as links. Otherwise what they point to is stored in their place.
    var storeLinks = false
    /// Names to leave out inside folders.
    var patterns: [String] = []
}

/// One file, folder or link to put into the archive.
struct SourceItem {
    enum Kind { case file, directory, link }

    var kind: Kind
    /// Where it is on disk.
    var path: String
    /// Its name in the archive, without the slash that marks a folder.
    var name: [UInt8]
    var size: UInt64
    var mode: UInt32
    var modified: FileTime
    var accessed: FileTime
    var created: FileTime?
    /// What a link points to.
    var target: [UInt8] = []
    /// The parts of a file, as a range of the list of tasks.
    var tasks: Range<Int> = 0..<0
}

/// Walks the items to add.
struct Scanner {
    let options: CreateOptions
    /// The archive being written, which must not be added to itself.
    let archiveIdentity: (dev: UInt64, ino: UInt64)?
    private let patterns: PatternSet
    var items: [SourceItem] = []
    var warnings = 0

    init(options: CreateOptions, archiveIdentity: (dev: UInt64, ino: UInt64)?) {
        self.options = options
        self.archiveIdentity = archiveIdentity
        patterns = PatternSet(options.patterns)
    }

    mutating func add(_ source: String) {
        let parts = source.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        guard let last = parts.last else { return }
        let name: [UInt8]
        if source.hasPrefix("/") || parts.contains("..") {
            name = Array(last.utf8)
        } else {
            name = Array(parts.joined(separator: "/").utf8)
        }
        var info = stat()
        guard Self.status(source, &info, follow: !options.storeLinks) == 0 else {
            warn(errno, source)
            return
        }
        visit(path: source, name: name, info: info, ancestors: [])
    }

    private mutating func visit(path: String, name: [UInt8], info: stat, ancestors: [(UInt64, UInt64)]) {
        if Stop.requested { return }
        let mode = Platform.mode(info)
        let identity = (UInt64(truncatingIfNeeded: info.st_dev), UInt64(truncatingIfNeeded: info.st_ino))
        var item = SourceItem(
            kind: .file, path: path, name: name, size: 0, mode: mode,
            modified: Platform.modificationTime(info), accessed: Platform.accessTime(info), created: Platform.birthTime(info)
        )
        switch Platform.type(of: mode) {
        case Platform.regularType:
            if let archive = archiveIdentity, archive.dev == identity.0, archive.ino == identity.1 { return }
            item.size = UInt64(max(0, info.st_size))
            items.append(item)
        case Platform.linkType:
            var buffer = [UInt8](repeating: 0, count: 4096)
            let length = readlink(path, &buffer, buffer.count)
            guard length >= 0 else {
                warn(errno, path)
                return
            }
            item.kind = .link
            item.target = Array(buffer.prefix(length))
            item.size = UInt64(length)
            items.append(item)
        case Platform.directoryType:
            // A link that leads back to a folder it is in would lead around in circles.
            if ancestors.contains(where: { $0 == identity }) { return }
            item.kind = .directory
            items.append(item)
            guard let names = Platform.names(in: path) else {
                warn(errno, path)
                return
            }
            let base = path.hasSuffix("/") ? path : path + "/"
            for child in names.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                let childName = String(bytes: child)
                // What the patterns name is left out inside folders, never the item itself.
                if patterns.matches(childName) { continue }
                let childPath = base + childName
                var childInfo = stat()
                guard Self.status(childPath, &childInfo, follow: !options.storeLinks) == 0 else {
                    // A link that points nowhere has nothing to put in its place.
                    warn(errno, childPath)
                    continue
                }
                visit(path: childPath, name: name + [0x2F] + child, info: childInfo, ancestors: ancestors + [identity])
            }
        default:
            // Sockets, pipes and devices do not belong in an archive.
            return
        }
    }

    private static func status(_ path: String, _ info: inout stat, follow: Bool) -> Int32 {
        follow ? stat(path, &info) : lstat(path, &info)
    }

    private mutating func warn(_ code: Int32, _ path: String) {
        warnings += 1
        // As 7-Zip says it: the reason, and the file on a line of its own.
        Console.shared.line("WARNING: \(Platform.describe(code))\n\(path)")
    }
}

/// The bytes of the archive, written in order, with a buffer in front.
final class ArchiveOutput {
    let descriptor: Int32
    let path: String
    /// Where the next byte goes.
    private(set) var position: UInt64 = 0
    private var buffer: [UInt8] = []
    private let capacity = 1 << 20

    struct Failure: Error {
        let code: Int32
    }

    init(path: String) throws {
        self.path = path
        descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw Failure(code: errno) }
        buffer.reserveCapacity(capacity)
    }

    func identity() -> (dev: UInt64, ino: UInt64)? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return (UInt64(truncatingIfNeeded: info.st_dev), UInt64(truncatingIfNeeded: info.st_ino))
    }

    func write(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try write($0) }
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        if buffer.count + bytes.count <= capacity {
            buffer.append(contentsOf: bytes)
            position += UInt64(bytes.count)
            return
        }
        try flush()
        if bytes.count >= capacity / 2 {
            try Self.writeAll(descriptor, bytes, at: position)
            position += UInt64(bytes.count)
        } else {
            buffer.append(contentsOf: bytes)
            position += UInt64(bytes.count)
        }
    }

    func flush() throws {
        guard !buffer.isEmpty else { return }
        let start = position - UInt64(buffer.count)
        try buffer.withUnsafeBytes { try Self.writeAll(descriptor, $0, at: start) }
        buffer.removeAll(keepingCapacity: true)
    }

    /// Writes over bytes that were written before: the sizes of an entry once it is done.
    func patch(_ bytes: [UInt8], at offset: UInt64) throws {
        try flush()
        try bytes.withUnsafeBytes { try Self.writeAll(descriptor, $0, at: offset) }
    }

    /// Takes back everything from `offset` on.
    func rewind(to offset: UInt64) throws {
        try flush()
        guard ftruncate(descriptor, off_t(offset)) == 0 else { throw Failure(code: errno) }
        position = offset
    }

    func closeFile() throws {
        try flush()
        guard close(descriptor) == 0 else { throw Failure(code: errno) }
    }

    private static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer, at offset: UInt64) throws {
        var done = 0
        while done < bytes.count {
            let written = pwrite(descriptor, bytes.baseAddress! + done, bytes.count - done, off_t(offset + UInt64(done)))
            if written > 0 {
                done += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                throw Failure(code: written < 0 ? errno : EIO)
            }
        }
    }
}

/// The parts of the files, compressed on many threads and handed to the writer in order.
final class CompressionPipeline: @unchecked Sendable {
    struct Task {
        let item: Int
        let offset: UInt64
        let length: Int
        let last: Bool
    }

    struct Result {
        /// What was read, when it is needed: in store mode, or when deflate did not make it smaller.
        var raw: [UInt8]?
        /// Deflated. Nil in store mode, and for data that does not shrink.
        var packed: [UInt8]?
        var crc: UInt32 = 0
        var length = 0
        /// errno of what failed, or -1 for a file that became shorter while it was read.
        var failure: Int32?

        /// The size of the part in a deflate stream: what deflate made of it, or the raw
        /// bytes in stored blocks when it was not worth compressing.
        var deflatedSize: Int {
            packed?.count ?? Deflater.storedSize(length)
        }
    }

    static let partSize = 1 << 20
    static let dictionarySize = 32 * 1024
    /// At most this many tasks are ahead of the writer, however small they are.
    static let maxAhead = 8192

    let tasks: [Task]
    private let paths: [String]
    private let level: Int32
    private let followLinks: Bool
    /// How much the tasks ahead of the writer may read, in bytes. The limit is on bytes and
    /// not on tasks: while one part of a megabyte is compressed, the others go on through
    /// many small files, and do not wait for it as soon as a few dozen are done.
    private let budget: Int
    private var ahead = 0
    private let gate = Gate()
    private var next = 0
    private var consumed = 0
    private var slots: [Result?]
    private var abandoned = false
    /// The task the writer waits for, so that only the worker that finishes it wakes it.
    private var awaited = -1

    init(items: [SourceItem], tasks: [Task], level: Int32, followLinks: Bool, threads: Int) {
        self.tasks = tasks
        paths = items.map(\.path)
        self.level = level
        self.followLinks = followLinks
        budget = max(16, threads * 3) * Self.partSize
        slots = Array(repeating: nil, count: max(1, min(Self.maxAhead, tasks.count)))
    }

    /// Whether a worker may take the next task. With the lock held.
    private var hasRoom: Bool {
        guard next < tasks.count else { return false }
        // The one the writer waits for is always taken.
        if next == consumed { return true }
        return next - consumed < slots.count && ahead + tasks[next].length <= budget
    }

    /// Starts the workers. They stop when every task is done, or when `abandon` is called.
    func start(threads: Int) -> DispatchGroup {
        let group = DispatchGroup()
        for _ in 0..<threads {
            group.enter()
            let thread = Thread { [self] in
                work()
                group.leave()
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
        return group
    }

    func abandon() {
        gate.lock()
        abandoned = true
        gate.unlock()
        gate.wakeAll()
    }

    /// The result of the next task, in order. Nil when the work was stopped.
    func take(_ index: Int) -> Result? {
        gate.lock()
        defer { gate.unlock() }
        precondition(index == consumed)
        while slots[index % slots.count] == nil {
            if Stop.requested || abandoned { return nil }
            awaited = index
            gate.waitForResult()
        }
        awaited = -1
        let result = slots[index % slots.count]
        slots[index % slots.count] = nil
        consumed += 1
        ahead -= tasks[index].length
        // There is room again: a waiting worker goes on, and wakes the next if it can.
        gate.signalRoom()
        return result
    }

    private func work() {
        let deflater = level > 0 ? Deflater(level: level) : nil
        while true {
            gate.lock()
            while next < tasks.count, !hasRoom, !abandoned, !Stop.requested {
                gate.waitForRoom()
            }
            guard next < tasks.count, !abandoned, !Stop.requested else {
                gate.unlock()
                return
            }
            let index = next
            next += 1
            ahead += tasks[index].length
            if hasRoom { gate.signalRoom() }
            gate.unlock()

            let result = run(tasks[index], deflater: deflater)
            gate.lock()
            slots[index % slots.count] = result
            if awaited == index { gate.signalResult() }
            gate.unlock()
        }
    }

    private func run(_ task: Task, deflater: Deflater?) -> Result {
        var result = Result()
        let descriptor = open(paths[task.item], O_RDONLY | O_CLOEXEC | (followLinks ? 0 : O_NOFOLLOW))
        guard descriptor >= 0 else {
            result.failure = errno
            return result
        }
        defer { close(descriptor) }
        // The 32 KiB before the part are its dictionary: one read gets both.
        let lead = deflater == nil ? 0 : Int(min(task.offset, UInt64(Self.dictionarySize)))
        let start = task.offset - UInt64(lead)
        let total = lead + task.length
        var buffer = [UInt8](unsafeUninitializedCapacity: total) { _, count in count = total }
        var read = 0
        while read < total {
            let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + read, total - read, off_t(start + UInt64(read))) }
            if count > 0 {
                read += count
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                result.failure = count < 0 ? errno : -1
                return result
            }
        }
        result.length = task.length
        var worthIt = false
        buffer.withUnsafeBytes { all in
            let input = UnsafeRawBufferPointer(rebasing: all[lead...])
            result.crc = Checksum.crc32(0, input)
            if let deflater, deflater.shrinks(input) {
                worthIt = true
                let dictionary = lead > 0 ? UnsafeRawBufferPointer(rebasing: all[..<lead]) : nil
                if let packed = deflater.compress(input, dictionary: dictionary, last: task.last) {
                    result.packed = packed
                } else {
                    result.failure = ENOMEM
                }
            }
        }
        // The bytes themselves are kept when they may be written as they are.
        if !worthIt || result.packed.map({ $0.count >= task.length }) == true {
            result.raw = lead == 0 ? buffer : Array(buffer[lead...])
        }
        return result
    }
}

/// Writes the archive: headers and data in order, the central directory at the end.
struct ArchiveWriter {
    let options: CreateOptions
    let output: ArchiveOutput
    var items: [SourceItem]
    private var central: [UInt8] = []
    private var entryCount = 0
    private var warnings = 0
    private var doneBytes: UInt64 = 0
    private var totalBytes: UInt64 = 0
    private var doneFiles = 0

    /// Entries up to this many parts are compressed completely before they are written, so
    /// that what does not get smaller can be stored instead. Larger ones are written as
    /// their parts come in.
    static let partsInMemory = 16
    /// How many parts of a larger entry are looked at to choose between deflate and store.
    static let partsThatDecide = 8

    init(options: CreateOptions, output: ArchiveOutput, items: [SourceItem]) {
        self.options = options
        self.output = output
        self.items = items
    }

    enum Outcome {
        case finished(warnings: Int)
        case stopped
    }

    mutating func run() throws -> Outcome {
        var tasks: [CompressionPipeline.Task] = []
        for index in items.indices where items[index].kind == .file {
            let size = items[index].size
            let first = tasks.count
            let partSize = UInt64(CompressionPipeline.partSize)
            let count = max(1, Int((size + partSize - 1) / partSize))
            for part in 0..<count {
                let offset = UInt64(part) * partSize
                tasks.append(.init(item: index, offset: offset, length: Int(min(partSize, size - min(size, offset))), last: part == count - 1))
            }
            items[index].tasks = first..<tasks.count
            totalBytes += size
        }

        let threads = max(1, min(options.threads, tasks.count))
        let pipeline = CompressionPipeline(items: items, tasks: tasks, level: options.level, followLinks: !options.storeLinks, threads: threads)
        let workers = pipeline.start(threads: threads)
        defer {
            pipeline.abandon()
            workers.wait()
        }

        for index in items.indices {
            if Stop.requested { return .stopped }
            let item = items[index]
            switch item.kind {
            case .directory:
                try writeEntry(item, method: ZipFormat.stored, crc: 0, packedSize: 0, data: [])
            case .link:
                try writeEntry(item, method: ZipFormat.stored, crc: Checksum.crc32(item.target), packedSize: UInt64(item.target.count), data: [item.target])
            case .file:
                let written: Bool
                if item.tasks.count <= Self.partsInMemory {
                    guard let done = try writeSmallFile(item, pipeline: pipeline) else { return .stopped }
                    written = done
                } else {
                    guard let done = try writeLargeFile(item, pipeline: pipeline) else { return .stopped }
                    written = done
                }
                if written { doneFiles += 1 }
            }
            Console.shared.progress(done: doneBytes, of: totalBytes, files: doneFiles, verb: "+", item: String(bytes: item.name))
        }
        Trace.mark("compressed and written")
        try finish()
        Console.shared.progress(done: totalBytes, of: totalBytes, files: doneFiles, verb: "+", item: "", force: true)
        Console.shared.finish()
        return .finished(warnings: warnings)
    }

    // MARK: Files

    /// Compressed completely, then written: deflated, or stored if that is not smaller.
    /// Returns whether it went in, nil when the work was stopped.
    private mutating func writeSmallFile(_ item: SourceItem, pipeline: CompressionPipeline) throws -> Bool? {
        var results: [CompressionPipeline.Result] = []
        for task in item.tasks {
            guard let result = pipeline.take(task) else { return nil }
            results.append(result)
        }
        doneBytes += item.size
        if let failure = results.first(where: { $0.failure != nil })?.failure {
            warn(failure, item.path)
            return false
        }
        var crc: UInt32 = 0
        var packedSize: UInt64 = 0
        for result in results {
            crc = Checksum.combine(crc, result.crc, secondLength: UInt64(result.length))
            packedSize += UInt64(options.level > 0 ? result.deflatedSize : result.length)
        }
        if options.level > 0, packedSize < item.size {
            let offset = output.position
            let zip64 = item.size >= ZipFormat.max32 || packedSize >= ZipFormat.max32
            try output.write(localHeader(item, method: ZipFormat.deflated, crc: crc, packedSize: packedSize, zip64: zip64))
            for (position, result) in results.enumerated() {
                try writeDeflated(result, last: position == results.count - 1)
            }
            try addCentral(item, method: ZipFormat.deflated, crc: crc, packedSize: packedSize, offset: offset, localZip64: zip64)
            return true
        }
        // Stored. A part that did get smaller left its bytes behind and is read again.
        var data: [[UInt8]] = []
        for (offset, result) in zip(item.tasks.indices, results) {
            if let raw = result.raw {
                data.append(raw)
            } else {
                let task = pipeline.tasks[item.tasks[offset]]
                guard let raw = Self.read(item.path, offset: task.offset, length: task.length, followLinks: !options.storeLinks) else {
                    warn(errno, item.path)
                    return false
                }
                data.append(raw)
            }
        }
        guard Checksum.crc32OfParts(data) == crc else {
            warnChanged(item.path)
            return false
        }
        try writeEntry(item, method: ZipFormat.stored, crc: crc, packedSize: item.size, data: data)
        return true
    }

    /// Written as the parts come in, with the sizes filled in at the end. Stored instead if
    /// deflate did not make it smaller.
    private mutating func writeLargeFile(_ item: SourceItem, pipeline: CompressionPipeline) throws -> Bool? {
        let start = output.position
        // The first parts decide: when none of them shrinks, the file is a video, a disk
        // image or an archive, and is stored as it is read, without being written twice.
        var method = ZipFormat.stored
        var firstParts: [CompressionPipeline.Result] = []
        if options.level > 0 {
            for task in item.tasks.prefix(Self.partsThatDecide) {
                guard let result = pipeline.take(task) else { return nil }
                firstParts.append(result)
                if result.raw == nil {
                    method = ZipFormat.deflated
                    break
                }
            }
        }
        // Sizes this close to 4 GiB may cross it once compressed: the Zip64 field is
        // reserved for them before it is known.
        let zip64 = item.size >= ZipFormat.max32 - (1 << 26)
        let header = localHeader(item, method: method, crc: 0, packedSize: 0, zip64: zip64)
        try output.write(header)
        var crc: UInt32 = 0
        var packedSize: UInt64 = 0
        var failure: Int32?
        for (position, task) in item.tasks.enumerated() {
            let taken = position < firstParts.count ? firstParts[position] : pipeline.take(task)
            guard let result = taken else { return nil }
            doneBytes += UInt64(result.length)
            if failure != nil { continue }
            if let problem = result.failure {
                failure = problem
                continue
            }
            let before = output.position
            if method == ZipFormat.deflated {
                try writeDeflated(result, last: task == item.tasks.upperBound - 1)
            } else if let raw = result.raw {
                try output.write(raw)
            } else {
                // A part that would have shrunk, of a file that is stored: read again.
                let part = pipeline.tasks[task]
                guard let raw = Self.read(item.path, offset: part.offset, length: part.length, followLinks: !options.storeLinks) else {
                    failure = errno
                    continue
                }
                guard Checksum.crc32(raw) == result.crc else {
                    failure = -1
                    continue
                }
                try output.write(raw)
            }
            crc = Checksum.combine(crc, result.crc, secondLength: UInt64(result.length))
            packedSize += output.position - before
            Console.shared.progress(done: doneBytes, of: totalBytes, files: doneFiles, verb: "+", item: String(bytes: item.name))
        }
        if let failure {
            try output.rewind(to: start)
            warn(failure, item.path)
            return false
        }
        if method == ZipFormat.deflated, packedSize >= item.size {
            // Did not get smaller: stored instead, read once more.
            try output.rewind(to: start)
            return try storeAgain(item, crc: crc)
        }
        try output.patch(localHeader(item, method: method, crc: crc, packedSize: packedSize, zip64: zip64), at: start)
        try addCentral(item, method: method, crc: crc, packedSize: packedSize, offset: start, localZip64: zip64)
        return true
    }

    private mutating func storeAgain(_ item: SourceItem, crc: UInt32) throws -> Bool {
        let start = output.position
        let zip64 = item.size >= ZipFormat.max32
        try output.write(localHeader(item, method: ZipFormat.stored, crc: crc, packedSize: item.size, zip64: zip64))
        var check: UInt32 = 0
        var offset: UInt64 = 0
        while offset < item.size {
            let length = Int(min(UInt64(4 << 20), item.size - offset))
            guard let bytes = Self.read(item.path, offset: offset, length: length, followLinks: !options.storeLinks) else {
                let code = errno
                try output.rewind(to: start)
                warn(code, item.path)
                return false
            }
            check = Checksum.combine(check, Checksum.crc32(bytes), secondLength: UInt64(length))
            try output.write(bytes)
            offset += UInt64(length)
            if Stop.requested { return false }
        }
        guard check == crc else {
            try output.rewind(to: start)
            warnChanged(item.path)
            return false
        }
        try addCentral(item, method: ZipFormat.stored, crc: crc, packedSize: item.size, offset: start, localZip64: zip64)
        return true
    }

    private static func read(_ path: String, offset: UInt64, length: Int, followLinks: Bool) -> [UInt8]? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | (followLinks ? 0 : O_NOFOLLOW))
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: length)
        var done = 0
        while done < length {
            let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + done, length - done, off_t(offset + UInt64(done))) }
            if count > 0 {
                done += count
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                if count == 0 { errno = EIO }
                return nil
            }
        }
        return buffer
    }

    private mutating func warn(_ code: Int32, _ path: String) {
        if code == -1 { return warnChanged(path) }
        warnings += 1
        // As 7-Zip says it: the reason, and the file on a line of its own.
        Console.shared.line("WARNING: \(Platform.describe(code))\n\(path)")
    }

    private mutating func warnChanged(_ path: String) {
        warnings += 1
        Console.shared.line("WARNING: The file changed while it was read\n\(path)")
    }

    // MARK: Records

    /// One part in the deflate stream of a file: as deflate made it, or in stored blocks.
    private func writeDeflated(_ result: CompressionPipeline.Result, last: Bool) throws {
        if let packed = result.packed {
            try output.write(packed)
        } else if let raw = result.raw {
            try raw.withUnsafeBytes { bytes in
                try Deflater.storedBlocks(bytes, last: last) { try output.write($0) }
            }
        }
    }

    private mutating func writeEntry(_ item: SourceItem, method: UInt16, crc: UInt32, packedSize: UInt64, data: [[UInt8]]) throws {
        let offset = output.position
        let zip64 = item.size >= ZipFormat.max32 || packedSize >= ZipFormat.max32
        try output.write(localHeader(item, method: method, crc: crc, packedSize: packedSize, zip64: zip64))
        for part in data { try output.write(part) }
        try addCentral(item, method: method, crc: crc, packedSize: packedSize, offset: offset, localZip64: zip64)
    }

    private func storedName(_ item: SourceItem) -> [UInt8] {
        item.kind == .directory ? item.name + [0x2F] : item.name
    }

    private func flags(_ name: [UInt8]) -> UInt16 {
        name.contains { $0 >= 0x80 } ? ZipFormat.utf8Flag : 0
    }

    private func versionNeeded(_ item: SourceItem, method: UInt16, zip64: Bool) -> UInt16 {
        if zip64 { return 45 }
        return method == ZipFormat.deflated || item.kind == .directory ? 20 : 10
    }

    /// Seconds since 1970 for the "UT" field, if they fit into it.
    private func unixTime(_ time: FileTime) -> UInt32? {
        time.seconds >= 0 && time.seconds <= Int(Int32.max) ? UInt32(time.seconds) : nil
    }

    private func unixTimeField(_ item: SourceItem) -> [UInt8] {
        guard let seconds = unixTime(item.modified) else { return [] }
        var field = RecordWriter(capacity: 9)
        field.u16(ZipFormat.unixTimeExtra)
        field.u16(5)
        field.u8(1)
        field.u32(seconds)
        return field.bytes
    }

    private func localHeader(_ item: SourceItem, method: UInt16, crc: UInt32, packedSize: UInt64, zip64: Bool) -> [UInt8] {
        let name = storedName(item)
        let dos = DosTime.encode(item.modified)
        var extra = RecordWriter()
        if zip64 {
            extra.u16(ZipFormat.zip64Extra)
            extra.u16(16)
            extra.u64(item.size)
            extra.u64(packedSize)
        }
        extra.append(unixTimeField(item))

        var header = RecordWriter(capacity: ZipFormat.localHeaderSize + name.count + extra.bytes.count)
        header.u32(ZipFormat.localHeader)
        header.u16(versionNeeded(item, method: method, zip64: zip64))
        header.u16(flags(name))
        header.u16(method)
        header.u16(dos.time)
        header.u16(dos.date)
        header.u32(crc)
        header.u32(zip64 ? UInt32.max : UInt32(packedSize))
        header.u32(zip64 ? UInt32.max : UInt32(item.size))
        header.u16(UInt16(name.count))
        header.u16(UInt16(extra.bytes.count))
        header.append(name)
        header.append(extra.bytes)
        return header.bytes
    }

    private mutating func addCentral(_ item: SourceItem, method: UInt16, crc: UInt32, packedSize: UInt64, offset: UInt64, localZip64: Bool) throws {
        let name = storedName(item)
        let dos = DosTime.encode(item.modified)
        let bigSize = item.size >= ZipFormat.max32
        let bigPacked = packedSize >= ZipFormat.max32
        let bigOffset = offset >= ZipFormat.max32
        var extra = RecordWriter()
        if bigSize || bigPacked || bigOffset {
            extra.u16(ZipFormat.zip64Extra)
            extra.u16(UInt16(8 * ((bigSize ? 1 : 0) + (bigPacked ? 1 : 0) + (bigOffset ? 1 : 0))))
            if bigSize { extra.u64(item.size) }
            if bigPacked { extra.u64(packedSize) }
            if bigOffset { extra.u64(offset) }
        }
        extra.append(unixTimeField(item))
        // The times as 7-Zip writes them, to a tenth of a microsecond.
        extra.u16(ZipFormat.ntfsExtra)
        extra.u16(32)
        extra.u32(0)
        extra.u16(1)
        extra.u16(24)
        extra.u64(NtfsTime.encode(item.modified))
        extra.u64(NtfsTime.encode(item.accessed))
        extra.u64(item.created.map(NtfsTime.encode) ?? 0)

        // The attributes as 7-Zip writes them on a Mac: those of Windows in the low bits, a
        // mark that the high bits hold the Unix mode, and the mode.
        var attributes = Platform.type(of: item.mode) == Platform.directoryType ? ZipFormat.directoryAttribute : ZipFormat.archiveAttribute
        if item.mode & 0o222 == 0 { attributes |= ZipFormat.readOnlyAttribute }
        attributes |= ZipFormat.unixExtensionAttribute | (item.mode & 0xFFFF) << 16

        let zip64 = bigSize || bigPacked || bigOffset
        var header = RecordWriter(capacity: ZipFormat.centralHeaderSize + name.count + extra.bytes.count)
        header.u32(ZipFormat.centralHeader)
        header.u16(ZipFormat.madeBy)
        header.u16(versionNeeded(item, method: method, zip64: zip64 || localZip64))
        header.u16(flags(name))
        header.u16(method)
        header.u16(dos.time)
        header.u16(dos.date)
        header.u32(crc)
        header.u32(bigPacked ? UInt32.max : UInt32(packedSize))
        header.u32(bigSize ? UInt32.max : UInt32(item.size))
        header.u16(UInt16(name.count))
        header.u16(UInt16(extra.bytes.count))
        header.u16(0)
        header.u16(0)
        header.u16(0)
        header.u32(attributes)
        header.u32(bigOffset ? UInt32.max : UInt32(offset))
        header.append(name)
        header.append(extra.bytes)
        central.append(contentsOf: header.bytes)
        entryCount += 1
    }

    /// The central directory and the records at the end.
    private mutating func finish() throws {
        let start = output.position
        try output.write(central)
        let size = UInt64(central.count)
        let count = UInt64(entryCount)
        let needsZip64 = count >= ZipFormat.max16 || start >= ZipFormat.max32 || size >= ZipFormat.max32
        var end = RecordWriter()
        if needsZip64 {
            let recordOffset = output.position
            end.u32(ZipFormat.zip64EndRecord)
            end.u64(44)
            end.u16(ZipFormat.madeBy)
            end.u16(45)
            end.u32(0)
            end.u32(0)
            end.u64(count)
            end.u64(count)
            end.u64(size)
            end.u64(start)
            end.u32(ZipFormat.zip64Locator)
            end.u32(0)
            end.u64(recordOffset)
            end.u32(1)
        }
        end.u32(ZipFormat.endRecord)
        end.u16(0)
        end.u16(0)
        end.u16(count >= ZipFormat.max16 ? UInt16.max : UInt16(count))
        end.u16(count >= ZipFormat.max16 ? UInt16.max : UInt16(count))
        end.u32(size >= ZipFormat.max32 ? UInt32.max : UInt32(size))
        end.u32(start >= ZipFormat.max32 ? UInt32.max : UInt32(start))
        end.u16(0)
        try output.write(end.bytes)
        try output.closeFile()
    }
}

extension Checksum {
    static func crc32OfParts(_ parts: [[UInt8]]) -> UInt32 {
        parts.reduce(0) { crc, part in part.withUnsafeBytes { crc32(crc, $0) } }
    }
}

/// `ozip a`, from start to end.
enum Create {
    static func run(_ options: CreateOptions) -> Int32 {
        let output: ArchiveOutput
        do {
            output = try ArchiveOutput(path: options.archive)
        } catch let failure as ArchiveOutput.Failure {
            Console.shared.line("ERROR: \(Platform.describe(failure.code))")
            Console.shared.line(Self.absolute(options.archive))
            return ExitCode.fatal
        } catch {
            return ExitCode.fatal
        }

        var scanner = Scanner(options: options, archiveIdentity: output.identity())
        for source in options.sources {
            scanner.add(source)
        }
        Trace.mark("scanned \(scanner.items.count) items")
        if Stop.requested {
            return stopped(output)
        }
        var writer = ArchiveWriter(options: options, output: output, items: scanner.items)
        do {
            switch try writer.run() {
            case .stopped:
                return stopped(output)
            case .finished(let warnings):
                let total = warnings + scanner.warnings
                if total == 0 { Console.shared.line("Everything is Ok") }
                return total == 0 ? ExitCode.ok : ExitCode.warning
            }
        } catch let failure as ArchiveOutput.Failure {
            unlink(options.archive)
            Console.shared.line("ERROR: \(Platform.describe(failure.code))")
            Console.shared.line(Self.absolute(options.archive))
            return ExitCode.fatal
        } catch {
            unlink(options.archive)
            Console.shared.line("ERROR: \(error)")
            return ExitCode.fatal
        }
    }

    private static func stopped(_ output: ArchiveOutput) -> Int32 {
        // Half an archive is worse than none.
        _ = close(output.descriptor)
        unlink(output.path)
        Console.shared.line("Break signaled")
        return ExitCode.stopped
    }

    static func absolute(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        return FileManager.default.currentDirectoryPath + "/" + path
    }
}

/// A lock with two conditions: one the writer waits on for a result, one the workers wait
/// on for room. Each is signalled only when its waiter can go on; the waits time out now
/// and then to see whether the work was stopped.
final class Gate: @unchecked Sendable {
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let result = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    private let room = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)

    init() {
        pthread_mutex_init(mutex, nil)
        pthread_cond_init(result, nil)
        pthread_cond_init(room, nil)
    }

    deinit {
        pthread_cond_destroy(room)
        pthread_cond_destroy(result)
        pthread_mutex_destroy(mutex)
        room.deallocate()
        result.deallocate()
        mutex.deallocate()
    }

    func lock() { pthread_mutex_lock(mutex) }
    func unlock() { pthread_mutex_unlock(mutex) }
    func signalResult() { pthread_cond_signal(result) }
    func signalRoom() { pthread_cond_signal(room) }

    func wakeAll() {
        pthread_cond_broadcast(result)
        pthread_cond_broadcast(room)
    }

    func waitForResult() { wait(result) }
    func waitForRoom() { wait(room) }

    private func wait(_ condition: UnsafeMutablePointer<pthread_cond_t>) {
        var deadline = timespec()
        clock_gettime(CLOCK_REALTIME, &deadline)
        deadline.tv_nsec += 100_000_000
        if deadline.tv_nsec >= 1_000_000_000 {
            deadline.tv_sec += 1
            deadline.tv_nsec -= 1_000_000_000
        }
        pthread_cond_timedwait(condition, mutex, &deadline)
    }
}
