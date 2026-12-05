#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization

/// The exit codes. Those up to 255 are 7-Zip's, so that the app reads them as it reads 7-Zip's.
enum ExitCode {
    static let ok: Int32 = 0
    /// Done, with warnings: a file that could not be read was left out.
    static let warning: Int32 = 1
    static let fatal: Int32 = 2
    static let usage: Int32 = 7
    static let stopped: Int32 = 255
    /// The archive is one the helper leaves to 7-Zip. Nothing was written.
    static let notHandled: Int32 = 100
}

/// SIGINT and SIGTERM ask the helper to stop, as they ask 7-Zip. Every loop that takes time
/// looks at this between two pieces of work.
enum Stop {
    static let flag = Atomic<Bool>(false)

    static var requested: Bool { flag.load(ordering: .relaxed) }

    static func install() {
        _ = flag.load(ordering: .relaxed)
        signal(SIGPIPE, SIG_IGN)
        signal(SIGINT) { _ in Stop.flag.store(true, ordering: .relaxed) }
        signal(SIGTERM) { _ in Stop.flag.store(true, ordering: .relaxed) }
    }
}

/// What the helper prints, in the shape 7-Zip prints it with -bb1 -bsp1: the app follows
/// both with the same parser. Progress is "37% 12 - name" written over itself with a
/// carriage return; messages are lines of their own.
final class Console: @unchecked Sendable {
    static let shared = Console()

    private let lock = NSLock()
    private var progressShown = false
    private var lastProgress: UInt64 = 0
    private let lastShown = Atomic<UInt64>(0)

    func line(_ text: String) {
        lock.withLock {
            emit((progressShown ? "\n" : "") + text + "\n")
            progressShown = false
        }
    }

    /// Shows how far the work is, at most ten times a second unless `force`. The name of
    /// the item is only made when it is shown: there can be a million of them.
    func progress(done: UInt64, of total: UInt64, files: Int, verb: Character, item: @autoclosure () -> String, force: Bool = false) {
        let now = Self.uptime()
        if !force, now &- lastShown.load(ordering: .relaxed) < 100_000_000 { return }
        let percent = total == 0 ? 100 : min(100, Int(Double(done) / Double(total) * 100))
        let name = item()
        lock.withLock {
            guard force || now &- lastProgress >= 100_000_000 else { return }
            lastProgress = now
            lastShown.store(now, ordering: .relaxed)
            emit("\r\(percent)% \(files)" + (name.isEmpty ? "" : " \(verb) \(name)"))
            progressShown = true
        }
    }

    func finish() {
        lock.withLock {
            if progressShown { emit("\n") }
            progressShown = false
        }
    }

    private func emit(_ text: String) {
        var bytes = Array(text.utf8)
        bytes.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(1, buffer.baseAddress! + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    static func uptime() -> UInt64 {
        var now = timespec()
        clock_gettime(CLOCK_MONOTONIC, &now)
        return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
    }
}

/// The time each phase takes, on standard error, when OZIP_TRACE is set.
enum Trace {
    static let enabled = ProcessInfo.processInfo.environment["OZIP_TRACE"] != nil
    nonisolated(unsafe) private static var last = Console.uptime()

    static func mark(_ phase: String) {
        guard enabled else { return }
        // The start is read first: it is set the first time it is read.
        let start = last
        let now = Console.uptime()
        let text = "trace: \(phase) \((now &- start) / 1_000_000) ms\n"
        last = now
        _ = text.withCString { write(2, $0, strlen($0)) }
    }
}
