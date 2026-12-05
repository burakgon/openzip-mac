#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// What differs between the systems the helper is built for. It ships for macOS; Linux is
/// where it is also tested.
enum Platform {
    static let typeMask: UInt32 = 0o170000
    static let directoryType: UInt32 = 0o040000
    static let regularType: UInt32 = 0o100000
    static let linkType: UInt32 = 0o120000

    static func type(of mode: UInt32) -> UInt32 { mode & typeMask }

    static func mode(_ info: stat) -> UInt32 { UInt32(info.st_mode) }

    static func modificationTime(_ info: stat) -> FileTime {
        #if canImport(Darwin)
        FileTime(info.st_mtimespec)
        #else
        FileTime(info.st_mtim)
        #endif
    }

    static func accessTime(_ info: stat) -> FileTime {
        #if canImport(Darwin)
        FileTime(info.st_atimespec)
        #else
        FileTime(info.st_atim)
        #endif
    }

    /// When the file was made. Linux has it only through statx, and it is not needed there.
    static func birthTime(_ info: stat) -> FileTime? {
        #if canImport(Darwin)
        FileTime(info.st_birthtimespec)
        #else
        nil
        #endif
    }

    /// The timespec that leaves a time as it is.
    static var omitTime: timespec {
        #if canImport(Darwin)
        timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
        #else
        timespec(tv_sec: 0, tv_nsec: (1 << 30) - 2)
        #endif
    }

    /// The bits a new file or folder may have: those the umask allows, and no set-user-ID,
    /// set-group-ID or sticky bit. 7-Zip uses the same mask.
    static let permissionMask: UInt32 = {
        let current = umask(0)
        umask(current)
        return ~UInt32(current) & 0o777
    }()

    static var processorCount: Int {
        max(1, ProcessInfo.processInfo.activeProcessorCount)
    }

    // MARK: Extended attributes

    /// The quarantine of macOS, on a file that is open.
    static func setQuarantine(_ mark: [UInt8], descriptor: Int32) {
        #if canImport(Darwin)
        _ = mark.withUnsafeBytes { fsetxattr(descriptor, quarantineName, $0.baseAddress, $0.count, 0, 0) }
        #endif
    }

    /// The quarantine of macOS, on a folder or a link (not on what it points to).
    static func setQuarantine(_ mark: [UInt8], path: String) {
        #if canImport(Darwin)
        _ = mark.withUnsafeBytes { setxattr(path, quarantineName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        #endif
    }

    private static let quarantineName = "com.apple.quarantine"

    // MARK: Folders

    /// The names in a folder as the file system has them, as bytes: "." and ".." left out.
    static func names(in path: String) -> [[UInt8]]? {
        guard let stream = opendir(path) else { return nil }
        defer { closedir(stream) }
        var result: [[UInt8]] = []
        while let entry = readdir(stream) {
            let name: [UInt8] = withUnsafePointer(to: &entry.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: UInt8.self, capacity: MemoryLayout.size(ofValue: tuple.pointee)) { bytes in
                    Array(UnsafeBufferPointer(start: bytes, count: strlen(UnsafeRawPointer(bytes).assumingMemoryBound(to: CChar.self))))
                }
            }
            if name == [0x2E] || name == [0x2E, 0x2E] { continue }
            result.append(name)
        }
        return result
    }

    /// errno as 7-Zip prints it: "errno=13 : Permission denied".
    static func describe(_ code: Int32) -> String {
        "errno=\(code) : \(String(cString: strerror(code)))"
    }
}

extension String {
    /// A path from bytes that came from the file system or an archive.
    init(bytes: [UInt8]) {
        self = String(decoding: bytes, as: UTF8.self)
    }
}
