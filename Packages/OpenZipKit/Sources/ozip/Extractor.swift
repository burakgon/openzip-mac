#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization

/// `ozip x` and `ozip t`: extracts the files of an archive on several threads at once, or
/// checks them against their checksums.
struct ExtractOptions {
    var archive = ""
    /// Where to extract to. Nil to test.
    var destination: String?
    /// The paths to extract, with everything under them. Nil for all.
    var selection: Set<[UInt8]>?
    var threads = Platform.processorCount
    /// The quarantine of the archive, to put on everything that comes out of it.
    var quarantine: [UInt8]?
}

/// What is to be done, worked out before anything is written.
struct ExtractionPlan {
    var files: [Int] = []
    var links: [(entry: Int, target: [UInt8])] = []
    var directories: [Int] = []
    /// Every folder to make: the folders of the archive and the ones its paths imply, each
    /// a piece of the path of an entry, a parent before what is in it.
    private(set) var folders: [ArraySlice<UInt8>] = []
    /// How many of the entries are AppleDouble files, which the app folds back in.
    var appleDouble = 0

    /// `destination` is where the files go, if they go anywhere.
    init(archive: ZipArchive, selection: Set<[UInt8]>?, destination: String?) throws {
        let entries = archive.entries
        let selection = selection.map(Selection.init)
        // A path longer than the system takes fails, and 7-Zip goes on with the others.
        if let destination {
            let base = destination.utf8.count + (destination.hasSuffix("/") ? 0 : 1)
            if entries.contains(where: { base + $0.path.count >= ZipFormat.longestPath && selection?.contains($0.path) != false }) {
                throw NotHandled("path too long")
            }
        }
        let names = try Self.checkNames(entries)

        // The folders to make, as the names are: each one by the folder it is in and its
        // own name, so that no path is hashed whole, however deep it is. A test makes none.
        let extracting = destination != nil
        var made: [Place: Int] = [:]
        for (index, entry) in entries.enumerated() {
            guard selection?.contains(entry.path) != false else { continue }
            // The folders its path implies, from the top down.
            var parent = 0
            var start = 0
            for slash in entry.path.indices where entry.path[slash] == 0x2F {
                if extracting { parent = Self.folder(entry.path, start..<slash, in: parent, made: &made, folders: &folders) }
                start = slash + 1
            }
            let parts = entry.path.split(separator: 0x2F)
            if parts.first?.elementsEqual("__MACOSX".utf8) == true || parts.last?.starts(with: [0x2E, 0x5F]) == true {
                appleDouble += 1
            }
            switch entry.kind {
            case .directory:
                try archive.checkLocalHeader(of: entry)
                if extracting { _ = Self.folder(entry.path, start..<entry.path.count, in: parent, made: &made, folders: &folders) }
                directories.append(index)
            case .file:
                files.append(index)
            case .link:
                let target = try Self.linkTarget(entry, archive: archive)
                try Self.checkLink(entry, target: target, names: names)
                links.append((index, target))
            }
        }
    }

    /// A name in a folder: the folder's number and the name.
    private struct Place: Hashable {
        var parent: Int
        var name: ArraySlice<UInt8>
    }

    /// The number of the folder that the part `range` of `path` names, in the folder
    /// numbered `parent`; a new one goes on the list of folders to make.
    private static func folder(
        _ path: [UInt8], _ range: Range<Int>, in parent: Int, made: inout [Place: Int], folders: inout [ArraySlice<UInt8>]
    ) -> Int {
        let place = Place(parent: parent, name: path[range])
        if let known = made[place] { return known }
        let number = made.count + 1
        made[place] = number
        folders.append(path[..<range.upperBound])
        return number
    }

    /// The paths to extract, with everything under them. Only paths of the lengths it has
    /// are looked up, so that a deep path is not hashed again for each of its folders.
    struct Selection {
        let paths: Set<[UInt8]>
        let lengths: Set<Int>

        init(_ paths: Set<[UInt8]>) {
            self.paths = paths
            lengths = Set(paths.map(\.count))
        }

        func contains(_ path: [UInt8]) -> Bool {
            if lengths.contains(path.count), paths.contains(path) { return true }
            for slash in path.indices where path[slash] == 0x2F && lengths.contains(slash) {
                if paths.contains(Array(path[..<slash])) { return true }
            }
            return false
        }
    }

    /// The same name for every spelling the file system takes as the same: on a Mac,
    /// upper and lower case and the two ways Unicode has of writing "é".
    static func key(_ path: [UInt8]) -> [UInt8] {
        if path.allSatisfy({ $0 < 0x80 }) {
            return path.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }
        }
        return Array(String(bytes: path).lowercased().precomposedStringWithCanonicalMapping.utf8)
    }

    /// The names of the archive as a tree, the way the file system compares them: each one
    /// by the folder it is in and its own name.
    private struct Names {
        struct Node {
            var number: Int
            /// The name as the archive spells it.
            var raw: ArraySlice<UInt8>
            var isFolder: Bool
            var isEntry: Bool
            var isLink: Bool
        }
        var nodes: [Place: Node] = [:]
    }

    /// Two entries for one place, a file where a folder has to be, or one name spelled two
    /// ways: what 7-Zip does then depends on the order of the entries, and is left to it.
    private static func checkNames(_ entries: [ZipEntry]) throws -> Names {
        var names = Names()
        names.nodes.reserveCapacity(entries.count * 2)
        // Far more folders than entries: deep paths, each in a folder of its own, made to
        // take time and memory. 7-Zip does what it always did with them.
        let most = 8 * entries.count + 100_000
        for entry in entries {
            let key = Self.key(entry.path)
            let rawParts = entry.path.split(separator: 0x2F, omittingEmptySubsequences: false)
            let keyParts = key.split(separator: 0x2F, omittingEmptySubsequences: false)
            guard rawParts.count == keyParts.count else { throw NotHandled("name changes its parts with its case") }
            var parent = 0
            for (depth, (raw, part)) in zip(rawParts, keyParts).enumerated() {
                let isEntry = depth == rawParts.count - 1
                let isFolder = !isEntry || entry.kind == .directory
                let place = Place(parent: parent, name: part)
                if let existing = names.nodes[place] {
                    guard existing.raw == raw else { throw NotHandled("names that differ only in case") }
                    guard existing.isFolder, isFolder, !(existing.isEntry && isEntry) else {
                        throw NotHandled("two entries for one place")
                    }
                    if isEntry { names.nodes[place]?.isEntry = true }
                    parent = existing.number
                } else {
                    let number = names.nodes.count + 1
                    guard number <= most else { throw NotHandled("many more folders than entries") }
                    names.nodes[place] = Names.Node(
                        number: number, raw: raw, isFolder: isFolder, isEntry: isEntry, isLink: isEntry && entry.kind == .link
                    )
                    parent = number
                }
            }
        }
        return names
    }

    private static func linkTarget(_ entry: ZipEntry, archive: ZipArchive) throws -> [UInt8] {
        var decoder = EntryDecoder(archive: archive, bufferSize: 4096)
        defer { decoder.release() }
        var target: [UInt8] = []
        let outcome = decoder.decode(entry) { bytes in
            target.append(contentsOf: bytes)
            return true
        }
        guard case .ok = outcome else { throw NotHandled("link data") }
        return target
    }

    /// The links 7-Zip makes as they are: relative ones that stay inside, and lead through
    /// no other link of the archive. 7-Zip ignores the others, depending on their order.
    private static func checkLink(_ entry: ZipEntry, target: [UInt8], names: Names) throws {
        guard !target.isEmpty, target.first != 0x2F, String(validating: target, as: UTF8.self) != nil,
              !target.contains(where: { $0 < 0x20 || $0 == 0x5C || $0 == 0x7F })
        else { throw NotHandled("link target") }
        let parts = target.split(separator: 0x2F, omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual([0x2E]) && !$0.elementsEqual([0x2E, 0x2E]) }) else {
            throw NotHandled("link target")
        }
        // Where it leads, from the top of the archive, followed down its names: once the
        // path leaves them, no link of the archive can be on its way.
        var resolved = entry.path.lastIndex(of: 0x2F).map { Array(entry.path[...$0]) } ?? []
        resolved += target
        let key = Self.key(resolved)
        guard key.count(where: { $0 == 0x2F }) == resolved.count(where: { $0 == 0x2F }) else { throw NotHandled("link target") }
        var parent = 0
        for part in key.split(separator: 0x2F, omittingEmptySubsequences: false) {
            guard let node = names.nodes[Place(parent: parent, name: part)] else { return }
            if node.isLink { throw NotHandled("link through a link") }
            parent = node.number
        }
    }
}

/// Reads the data of one entry: checks its local header, inflates it if it is deflated,
/// and checks what comes out against the sizes and the checksum.
struct EntryDecoder {
    let archive: ZipArchive
    private let inflater = Inflater()
    private let bufferSize: Int
    private var input: UnsafeMutableRawBufferPointer
    private var output: UnsafeMutableRawBufferPointer

    enum Outcome: Equatable {
        case ok
        /// The words 7-Zip uses, so that the app reads them the same.
        case failed(String)
        /// The local header does not agree with the central one.
        case notHandled(String)
        /// What the data is written to failed: errno.
        case writeFailed(Int32)
        case stopped
    }

    init(archive: ZipArchive, bufferSize: Int = 512 * 1024) {
        self.archive = archive
        self.bufferSize = bufferSize
        input = .allocate(byteCount: bufferSize, alignment: 16)
        output = .allocate(byteCount: bufferSize, alignment: 16)
    }

    func release() {
        input.deallocate()
        output.deallocate()
    }

    /// Hands what comes out to `sink`, which returns false when it could not take it.
    mutating func decode(_ entry: ZipEntry, sink: (UnsafeRawBufferPointer) -> Bool) -> Outcome {
        // The local header and the start of the data, in one read.
        let available = entry.limit - entry.headerOffset
        let first = Int(min(UInt64(bufferSize), available))
        guard let start = read(at: entry.headerOffset, count: first), start >= ZipFormat.localHeaderSize else {
            return .failed("Unexpected end of data")
        }
        // Only the header is copied out: the rest of what was read is data.
        let headerLength = ZipFormat.localHeaderSize + Int(input.load(fromByteOffset: 26, as: UInt8.self)) + Int(input.load(fromByteOffset: 27, as: UInt8.self)) << 8
            + Int(input.load(fromByteOffset: 28, as: UInt8.self)) + Int(input.load(fromByteOffset: 29, as: UInt8.self)) << 8
        let header = Array(UnsafeRawBufferPointer(rebasing: input[..<min(start, headerLength)]))
        let dataOffset: UInt64
        do {
            dataOffset = try archive.dataOffset(of: entry, header: header)
        } catch let problem as NotHandled {
            return .notHandled(problem.reason)
        } catch {
            return .notHandled("local header")
        }

        var crc: UInt32 = 0
        var produced: UInt64 = 0
        var position = dataOffset
        let end = dataOffset + entry.packedSize
        // What was read already, past the header.
        let skip = Int(dataOffset - entry.headerOffset)
        var pending = skip < start ? (skip, min(start, skip + Int(entry.packedSize))) : (0, 0)
        if skip < start { position = dataOffset + UInt64(pending.1 - pending.0) }

        if entry.method == ZipFormat.stored {
            while true {
                if pending.0 < pending.1 {
                    let piece = UnsafeRawBufferPointer(rebasing: input[pending.0..<pending.1])
                    crc = Checksum.crc32(crc, piece)
                    produced += UInt64(piece.count)
                    guard sink(piece) else { return .writeFailed(errno) }
                    pending = (0, 0)
                }
                if position >= end { break }
                if Stop.requested { return .stopped }
                let count = Int(min(UInt64(bufferSize), end - position))
                guard read(at: position, count: count) == count else { return .failed("Unexpected end of data") }
                position += UInt64(count)
                pending = (0, count)
            }
        } else {
            guard inflater.reset() else { return .failed("Data Error") }
            var finished = false
            while !finished {
                if pending.0 >= pending.1, position < end {
                    if Stop.requested { return .stopped }
                    let count = Int(min(UInt64(bufferSize), end - position))
                    guard read(at: position, count: count) == count else { return .failed("Unexpected end of data") }
                    position += UInt64(count)
                    pending = (0, count)
                }
                // Never more out than the entry says it holds, and one byte to notice more.
                let room = Int(min(UInt64(bufferSize), entry.size - produced + 1))
                let piece = UnsafeRawBufferPointer(rebasing: input[pending.0..<pending.1])
                let step = inflater.inflate(piece, into: UnsafeMutableRawBufferPointer(rebasing: output[..<room]))
                pending.0 += step.consumed
                if step.produced > 0 {
                    produced += UInt64(step.produced)
                    // More than the entry says it holds. 7-Zip stops at its size and checks
                    // what came out until then: that is left to it.
                    guard produced <= entry.size else { return .notHandled("more data than the entry holds") }
                    let out = UnsafeRawBufferPointer(rebasing: output[..<step.produced])
                    crc = Checksum.crc32(crc, out)
                    guard sink(out) else { return .writeFailed(errno) }
                }
                switch step.status {
                case .end:
                    finished = true
                    if pending.0 < pending.1 || position < end {
                        return .failed("There are some data after the end of the payload data")
                    }
                case .broken:
                    return .failed("Data Error")
                case .working:
                    // No step forward: the data ends too soon, or is not deflate.
                    if step.consumed == 0 && step.produced == 0 {
                        return .failed(pending.0 >= pending.1 && position >= end ? "Unexpected end of data" : "Data Error")
                    }
                }
            }
        }
        guard produced == entry.size else { return .failed("Data Error") }
        guard crc == entry.crc else { return .failed("CRC Failed") }
        return .ok
    }

    /// Reads into the input buffer. Returns how much it read: less at the end of the file.
    private func read(at offset: UInt64, count: Int) -> Int? {
        var done = 0
        while done < count {
            let read = pread(archive.descriptor, input.baseAddress! + done, count - done, off_t(offset + UInt64(done)))
            if read > 0 {
                done += read
            } else if read < 0 && errno == EINTR {
                continue
            } else if read == 0 {
                break
            } else {
                return nil
            }
        }
        return done
    }
}

/// What the threads that extract share.
final class ExtractionWork: @unchecked Sendable {
    let archive: ZipArchive
    let options: ExtractOptions
    let order: [Int]
    let total: UInt64
    private let next = Atomic<Int>(0)
    private let lock = NSLock()
    private(set) var done: UInt64 = 0
    private(set) var files = 0
    private(set) var failures = 0
    private(set) var notHandled: String?
    private(set) var fatal = false

    init(archive: ZipArchive, options: ExtractOptions, files: [Int]) {
        self.archive = archive
        self.options = options
        // The large files first, so that no thread is left with one at the end; the others
        // in the order of the archive.
        let large = files.filter { archive.entries[$0].packedSize > 4 << 20 }.sorted { archive.entries[$0].packedSize > archive.entries[$1].packedSize }
        order = large + files.filter { archive.entries[$0].packedSize <= 4 << 20 }
        total = files.reduce(0) { $0 + archive.entries[$1].size }
    }

    var shouldStop: Bool {
        Stop.requested || lock.withLock { notHandled != nil || fatal }
    }

    func run(threads: Int) {
        let group = DispatchGroup()
        for _ in 0..<max(1, min(threads, order.count)) {
            group.enter()
            let thread = Thread { [self] in
                work()
                group.leave()
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
        group.wait()
    }

    private func work() {
        var decoder = EntryDecoder(archive: archive)
        defer { decoder.release() }
        while !shouldStop {
            let position = next.wrappingAdd(1, ordering: .relaxed).oldValue
            guard position < order.count else { return }
            let entry = archive.entries[order[position]]
            let outcome = options.destination == nil ? test(entry, &decoder) : extract(entry, &decoder)
            record(entry, outcome)
        }
    }

    private func test(_ entry: ZipEntry, _ decoder: inout EntryDecoder) -> EntryDecoder.Outcome {
        decoder.decode(entry) { _ in true }
    }

    private func extract(_ entry: ZipEntry, _ decoder: inout EntryDecoder) -> EntryDecoder.Outcome {
        let path = Extract.fullPath(entry.path, in: options.destination!)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o666)
        guard descriptor >= 0 else {
            // Something is there already: two names the file system takes for one.
            if errno == EEXIST || errno == EISDIR || errno == ELOOP { return .notHandled("names that are the same on this disk") }
            return .writeFailed(errno)
        }
        defer { close(descriptor) }
        // The quarantine first: a file that is not written to its end stays all the same.
        if let mark = options.quarantine { Platform.setQuarantine(mark, descriptor: descriptor) }
        let outcome = decoder.decode(entry) { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        switch outcome {
        case .ok, .failed:
            // A file that failed its check stays, as with 7-Zip: the app decides.
            var times = [entry.accessed?.timespecValue ?? Platform.omitTime, entry.modified.timespecValue]
            _ = futimens(descriptor, &times)
            if let mode = entry.mode { _ = fchmod(descriptor, mode_t(mode)) }
        default:
            break
        }
        return outcome
    }

    private func record(_ entry: ZipEntry, _ outcome: EntryDecoder.Outcome) {
        let verb: Character = options.destination == nil ? "T" : "-"
        let (doneNow, filesNow): (UInt64, Int) = lock.withLock {
            done += entry.size
            switch outcome {
            case .ok:
                files += 1
            case .failed:
                files += 1
                failures += 1
            case .notHandled(let reason):
                if notHandled == nil { notHandled = reason }
            case .writeFailed:
                fatal = true
            case .stopped:
                break
            }
            return (done, files)
        }
        switch outcome {
        case .failed(let reason):
            Console.shared.line("ERROR: \(reason) : \(entry.display)")
        case .writeFailed(let code):
            Console.shared.line("ERROR: \(Platform.describe(code))")
            Console.shared.line(Extract.fullPath(entry.path, in: options.destination ?? ""))
        default:
            Console.shared.progress(done: doneNow, of: total, files: filesNow, verb: verb, item: entry.display)
        }
    }
}

/// `ozip x` and `ozip t`, from start to end.
enum Extract {
    static func fullPath<Path: Collection<UInt8>>(_ path: Path, in root: String) -> String {
        (root.hasSuffix("/") ? root : root + "/") + String(decoding: path, as: UTF8.self)
    }

    static func run(_ options: ExtractOptions) -> Int32 {
        let archive: ZipArchive
        let plan: ExtractionPlan
        do {
            archive = try ZipArchive.open(options.archive)
            Trace.mark("read \(archive.entries.count) entries")
            plan = try ExtractionPlan(archive: archive, selection: options.selection, destination: options.destination)
            Trace.mark("planned")
        } catch let problem as NotHandled {
            return notHandled(problem.reason)
        } catch {
            return notHandled("\(error)")
        }
        defer { close(archive.descriptor) }

        if let destination = options.destination {
            // The destination itself, if it is not there yet, as 7-Zip makes it.
            var made = ""
            for part in destination.split(separator: "/", omittingEmptySubsequences: false) {
                made += made.isEmpty && part.isEmpty ? "/" : (made.isEmpty || made.hasSuffix("/") ? "" : "/") + part
                if !part.isEmpty { _ = mkdir(made, 0o777) }
            }
            for folder in plan.folders {
                let path = fullPath(folder, in: destination)
                if mkdir(path, 0o777) == 0 {
                    if let mark = options.quarantine { Platform.setQuarantine(mark, path: path) }
                    continue
                }
                let code = errno
                var info = stat()
                if code == EEXIST, lstat(path, &info) == 0, Platform.type(of: Platform.mode(info)) == Platform.directoryType { continue }
                if code == EEXIST { return notHandled("names that are the same on this disk") }
                Console.shared.line("ERROR: \(Platform.describe(code))")
                Console.shared.line(path)
                return ExitCode.fatal
            }
        }

        Trace.mark("made \(plan.folders.count) folders")
        let work = ExtractionWork(archive: archive, options: options, files: plan.files)
        work.run(threads: options.threads)
        Trace.mark("wrote \(plan.files.count) files")
        if let reason = work.notHandled { return notHandled(reason) }
        if Stop.requested { return stopped() }
        if work.fatal { return ExitCode.fatal }

        var files = work.files
        var failures = work.failures
        if let destination = options.destination {
            for (index, target) in plan.links {
                let entry = archive.entries[index]
                let path = fullPath(entry.path, in: destination)
                guard symlink(String(bytes: target), path) == 0 else {
                    let code = errno
                    if code == EEXIST { return notHandled("names that are the same on this disk") }
                    Console.shared.line("ERROR: \(Platform.describe(code))")
                    Console.shared.line(path)
                    return ExitCode.fatal
                }
                var times = [entry.accessed?.timespecValue ?? Platform.omitTime, entry.modified.timespecValue]
                _ = utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW)
                if let mark = options.quarantine { Platform.setQuarantine(mark, path: path) }
                files += 1
            }
            // The folders last, once nothing more is written into them.
            for index in plan.directories {
                let entry = archive.entries[index]
                let path = fullPath(entry.path, in: destination)
                if let mode = entry.mode { _ = chmod(path, mode_t(mode)) }
                var times = [entry.accessed?.timespecValue ?? Platform.omitTime, entry.modified.timespecValue]
                _ = utimensat(AT_FDCWD, path, &times, 0)
            }
        } else {
            // Testing: the data of the links is checked too.
            var decoder = EntryDecoder(archive: archive, bufferSize: 4096)
            defer { decoder.release() }
            for (index, _) in plan.links {
                let entry = archive.entries[index]
                if case .failed(let reason) = decoder.decode(entry, sink: { _ in true }) {
                    Console.shared.line("ERROR: \(reason) : \(entry.display)")
                    failures += 1
                }
                files += 1
            }
        }

        Trace.mark("links and folders")
        let verb: Character = options.destination == nil ? "T" : "-"
        Console.shared.progress(done: work.total, of: work.total, files: files, verb: verb, item: "", force: true)
        Console.shared.finish()
        let size = plan.files.reduce(UInt64(0)) { $0 + archive.entries[$1].size } + plan.links.reduce(UInt64(0)) { $0 + archive.entries[$1.entry].size }
        if failures == 0 {
            Console.shared.line("Everything is Ok")
        } else {
            Console.shared.line("Sub items Errors: \(failures)")
            Console.shared.line("Archives with Errors: 1")
        }
        Console.shared.line("")
        if !plan.directories.isEmpty { Console.shared.line("Folders: \(plan.directories.count)") }
        if files != 1 || !plan.directories.isEmpty { Console.shared.line("Files: \(files)") }
        Console.shared.line("Size:       \(size)")
        Console.shared.line("Compressed: \(archive.size)")
        Console.shared.line("AppleDouble: \(plan.appleDouble)")
        return failures == 0 ? ExitCode.ok : ExitCode.fatal
    }

    private static func notHandled(_ reason: String) -> Int32 {
        Console.shared.line("Not handled: \(reason)")
        return ExitCode.notHandled
    }

    private static func stopped() -> Int32 {
        Console.shared.line("Break signaled")
        return ExitCode.stopped
    }
}
