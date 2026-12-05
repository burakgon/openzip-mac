import Foundation
import Testing
@testable import OpenZipKit

/// The zip helper makes and reads zip archives on every core at once. What it makes has
/// to be what 7-Zip makes, what it extracts what 7-Zip extracts, and what it does not
/// take on has to reach 7-Zip untouched.
@Suite("The zip helper")
struct ZipHelperTests {
    let engine = Fixtures.engine
    let sevenZip = Fixtures.sevenZipEngine

    @Test func isBuiltNextToTheTests() {
        #expect(Fixtures.zipHelper != nil, "ozip was not found: swift test builds it, or OPENZIP_OZIP names it")
    }

    /// The sample folder, with a file of many parts that compresses, one that does not,
    /// and times in the past.
    private func sample(_ scratch: Scratch) throws -> URL {
        let sample = try scratch.sample()
        try scratch.file("Sample/large.txt", String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 200_000))
        try scratch.file("Sample/random.bin", bytes: 3_000_000)
        try scratch.file("Sample/read only.txt", "do not change")
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: scratch.path("Sample/read only.txt").path)
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_001.25)], ofItemAtPath: scratch.path("Sample/hello.txt").path)
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_400_000_000)], ofItemAtPath: scratch.path("Sample/docs").path)
        return sample
    }

    @Test func writesWhat7ZipWrites() async throws {
        let scratch = try Scratch()
        let sample = try sample(scratch)
        let mine = scratch.path("mine.zip")
        let theirs = scratch.path("theirs.zip")
        _ = try await engine.compress(CompressionJob(sources: [sample], archive: mine))
        _ = try await sevenZip.compress(CompressionJob(sources: [sample], archive: theirs))

        // Both read by 7-Zip.
        let a = try await sevenZip.list(mine)
        let b = try await sevenZip.list(theirs)
        #expect(a.paths == b.paths)
        #expect(a.info.errors.isEmpty && a.info.warnings.isEmpty)
        for expected in b.entries {
            let entry = try #require(a.entry(expected.path))
            #expect(entry.isDirectory == expected.isDirectory, "\(expected.path)")
            #expect(entry.isSymbolicLink == expected.isSymbolicLink, "\(expected.path)")
            #expect(entry.linkTarget == expected.linkTarget, "\(expected.path)")
            #expect(entry.size == expected.size, "\(expected.path)")
            #expect(entry.crc == expected.crc, "\(expected.path)")
            #expect(entry.permissions == expected.permissions, "\(expected.path)")
            #expect(entry.modified == expected.modified, "\(expected.path)")
        }
        #expect(try await sevenZip.test(mine).isClean)
        #expect(try await engine.test(mine).isClean)
    }

    @Test func extractsWhat7ZipExtracts() async throws {
        let scratch = try Scratch()
        let sample = try sample(scratch)
        let archive = scratch.path("a.zip")
        _ = try await sevenZip.compress(CompressionJob(sources: [sample], archive: archive))
        let listing = try await sevenZip.list(archive)
        _ = try await engine.extract(ExtractionJob(archive: archive, destination: scratch.path("mine"), listing: listing))
        _ = try await sevenZip.extract(ExtractionJob(archive: archive, destination: scratch.path("theirs"), listing: listing))

        let paths = scratch.contents(of: "theirs")
        #expect(scratch.contents(of: "mine") == paths)
        let files = FileManager.default
        for path in paths {
            let a = try files.attributesOfItem(atPath: scratch.path("mine/\(path)").path)
            let b = try files.attributesOfItem(atPath: scratch.path("theirs/\(path)").path)
            let type = b[.type] as? FileAttributeType
            #expect(a[.type] as? FileAttributeType == type, "\(path)")
            #expect(a[.posixPermissions] as? Int == b[.posixPermissions] as? Int, "\(path)")
            // The folder at the top was moved into place, which may touch its time.
            if path != "Sample" {
                #expect(a[.modificationDate] as? Date == b[.modificationDate] as? Date, "\(path)")
            }
            if type == .typeRegular {
                #expect(files.contentsEqual(atPath: scratch.path("mine/\(path)").path, andPath: scratch.path("theirs/\(path)").path), "\(path)")
            } else if type == .typeSymbolicLink {
                #expect(try files.destinationOfSymbolicLink(atPath: scratch.path("mine/\(path)").path)
                    == files.destinationOfSymbolicLink(atPath: scratch.path("theirs/\(path)").path))
            }
        }
    }

    @Test func extractsASelection() async throws {
        let scratch = try Scratch()
        let sample = try sample(scratch)
        let archive = scratch.path("a.zip")
        _ = try await engine.compress(CompressionJob(sources: [sample], archive: archive))
        var job = ExtractionJob(archive: archive, destination: scratch.path("out"), listing: try await engine.list(archive))
        job.items = [.init(path: "Sample/docs"), .init(path: "Sample/large.txt")]
        let result = try await engine.extract(job)
        #expect(result.report.isClean)
        #expect(scratch.contents(of: "out") == [
            "docs", "docs/Türkçe şğü İı.txt", "docs/deep", "docs/deep/notes.md", "docs/日本語.txt", "large.txt",
        ])
        #expect(scratch.text("out/large.txt") == String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 200_000))
    }

    /// A password, two entries for one name: archives the helper leaves to 7-Zip come out
    /// as 7-Zip has them.
    @Test func leavesWhatItDoesNotTakeOnTo7Zip() async throws {
        let scratch = try Scratch()
        let sample = try sample(scratch)
        let locked = scratch.path("locked.zip")
        _ = try await engine.compress(CompressionJob(sources: [sample], archive: locked, password: "secret"))
        let opened = try await engine.extract(ExtractionJob(archive: locked, destination: scratch.path("locked"), password: "secret"))
        #expect(opened.report.isClean)
        #expect(scratch.text("locked/Sample/hello.txt") == "hello world\n")
        #expect(try await engine.test(locked, password: "secret").isClean)

        let script = """
        import zipfile, sys
        z = zipfile.ZipFile(sys.argv[1], 'w')
        z.writestr('same.txt', 'first')
        z.writestr('same.txt', 'second')
        z.writestr('Readme.txt', 'upper')
        z.writestr('README.txt', 'lower')
        z.close()
        """
        try scratch.file("make.py", script)
        try scratch.run("/usr/bin/python3", ["-I", "make.py", "twice.zip"])
        let twice = scratch.path("twice.zip")
        _ = try await engine.extract(ExtractionJob(archive: twice, destination: scratch.path("mine")))
        _ = try await sevenZip.extract(ExtractionJob(archive: twice, destination: scratch.path("theirs")))
        #expect(scratch.contents(of: "mine") == scratch.contents(of: "theirs"))
        #expect(scratch.text("mine/same.txt") == scratch.text("theirs/same.txt"))
    }

    /// Archives made to be read in two ways. In the first, the comment holds an end record
    /// of its own, which makes 7-Zip read the local headers one after the other, and between
    /// them is an entry the directory does not list. In the second, the data holds more
    /// than its entry says. Both have to come out as 7-Zip has them.
    @Test func readsWhat7ZipReadsInArchivesMadeToMislead() async throws {
        let scratch = try Scratch()
        let script = #"""
        import struct, zlib, sys
        def local(name, data, method=0, crc=None, size=None):
            crc = zlib.crc32(data) if crc is None else crc
            size = len(data) if size is None else size
            return struct.pack('<IHHHHHIIIHH', 0x04034b50, 20, 0, method, 0, 0x21, crc, len(data), size, len(name), 0) + name + data
        def central(name, offset, data, method=0, crc=None, size=None):
            crc = zlib.crc32(data) if crc is None else crc
            size = len(data) if size is None else size
            return struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 0x0314, 20, 0, method, 0, 0x21, crc, len(data), size,
                               len(name), 0, 0, 0, 0, 0o100644 << 16, offset) + name
        def end(count, size, offset, comment=b''):
            return struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, count, count, size, offset, len(comment)) + comment
        first = local(b'a.txt', b'GOOD')
        hidden = local(b'a.txt', b'EVIL') + local(b'hidden.txt', b'HIDDEN')
        directory = central(b'a.txt', 0, b'GOOD')
        comment = b'PK\x05\x06' + b'\x00' * 18 + b'X'
        open(sys.argv[1], 'wb').write(first + hidden + directory + end(1, len(directory), len(first + hidden), comment))
        plain = b'0123456789' * 20
        packer = zlib.compressobj(6, zlib.DEFLATED, -15)
        packed = packer.compress(plain) + packer.flush()
        head = local(b's.txt', packed, method=8, crc=zlib.crc32(plain[:50]), size=50)
        directory = central(b's.txt', 0, packed, method=8, crc=zlib.crc32(plain[:50]), size=50)
        open(sys.argv[2], 'wb').write(head + directory + end(1, len(directory), len(head)))
        """#
        try scratch.file("make.py", script)
        try scratch.run("/usr/bin/python3", ["-I", "make.py", "two.zip", "long.zip"])
        for name in ["two", "long"] {
            let archive = scratch.path("\(name).zip")
            let mine = try await engine.extract(ExtractionJob(archive: archive, destination: scratch.path("mine-\(name)")))
            let theirs = try await sevenZip.extract(ExtractionJob(archive: archive, destination: scratch.path("theirs-\(name)")))
            #expect(mine.report.failures.map(\.path) == theirs.report.failures.map(\.path), "\(name)")
            let paths = scratch.contents(of: "theirs-\(name)")
            #expect(!paths.isEmpty, "\(name)")
            #expect(scratch.contents(of: "mine-\(name)") == paths, "\(name)")
            for path in paths {
                #expect(scratch.text("mine-\(name)/\(path)") == scratch.text("theirs-\(name)/\(path)"), "\(name)/\(path)")
            }
        }
        #expect(scratch.text("mine-two/hidden.txt") == "HIDDEN")
        #expect(scratch.text("mine-long/s.txt")?.count == 50)
    }

    @Test func findsTheDamageInAFileOfManyParts() async throws {
        let scratch = try Scratch()
        try scratch.file("data/large.txt", String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. ", count: 300_000))
        let archive = scratch.path("d.zip")
        _ = try await engine.compress(CompressionJob(sources: [scratch.path("data")], archive: archive))
        #expect(try await engine.test(archive).isClean)

        var data = try Data(contentsOf: archive)
        let middle = data.count / 2
        for index in middle..<middle + 8 { data[index] ^= 0x55 }
        try data.write(to: archive)
        let report = try await engine.test(archive)
        #expect(report.failures.map(\.path) == ["data/large.txt"])
    }

    @Test func choosesWhatItTakesOn() throws {
        let scratch = try Scratch()
        var job = CompressionJob(sources: [scratch.url], archive: scratch.path("new.zip"))
        #expect(ArchiveEngine.zipHelperLevel(for: job) == 6)
        let levels: [(CompressionLevel, Int?)] = [(.store, 0), (.fastest, 1), (.fast, 4), (.normal, 6), (.maximum, nil), (.ultra, nil)]
        for (level, expected) in levels {
            job.options.level = level
            #expect(ArchiveEngine.zipHelperLevel(for: job) == expected, "\(level)")
        }
        job.options.level = .normal

        job.password = "secret"
        #expect(ArchiveEngine.zipHelperLevel(for: job) == nil)
        job.password = ""
        #expect(ArchiveEngine.zipHelperLevel(for: job) == 6)
        job.password = nil

        job.options.method = "BZip2"
        #expect(ArchiveEngine.zipHelperLevel(for: job) == nil)
        job.options.method = "Deflate"
        #expect(ArchiveEngine.zipHelperLevel(for: job) == 6)
        job.options.method = nil

        job.options.volumeSize = 10 << 20
        #expect(ArchiveEngine.zipHelperLevel(for: job) == nil)
        job.options.volumeSize = nil

        job.options.format = .sevenZip
        #expect(ArchiveEngine.zipHelperLevel(for: job) == nil)
        job.options.format = .zip

        // Adding to an archive that exists is 7-Zip's.
        try scratch.file("new.zip", "there")
        #expect(ArchiveEngine.zipHelperLevel(for: job) == nil)
    }

    @Test func knowsAZipByItsStart() async throws {
        let scratch = try Scratch()
        let sample = try scratch.sample()
        _ = try await engine.compress(CompressionJob(sources: [sample], archive: scratch.path("a.zip")))
        _ = try await engine.compress(CompressionJob(sources: [sample], archive: scratch.path("a.7z"), options: CompressionOptions(format: .sevenZip)))
        try scratch.file("empty", "")
        #expect(ArchiveEngine.startsLikeZip(scratch.path("a.zip")))
        #expect(!ArchiveEngine.startsLikeZip(scratch.path("a.7z")))
        #expect(!ArchiveEngine.startsLikeZip(scratch.path("empty")))
        #expect(!ArchiveEngine.startsLikeZip(scratch.path("missing")))
    }

    @Test func readsHowManyAppleDoubleFilesCameOut() {
        var output = OperationOutput()
        _ = output.feed(Data("Everything is Ok\n\nFolders: 2\nFiles: 3\nSize:       10\nCompressed: 300\nAppleDouble: 2\n".utf8))
        #expect(output.appleDoubleFiles == 2)
        #expect(output.fileCount == 3)

        var fromSevenZip = OperationOutput()
        _ = fromSevenZip.feed(Data("Everything is Ok\n\nFiles: 3\n".utf8))
        #expect(fromSevenZip.appleDoubleFiles == nil)
    }
}
