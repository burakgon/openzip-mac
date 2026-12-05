import Foundation

// OpenZip's helper for zip archives: creates them and extracts them on every core.
//
//   ozip a [-mx=level] [-mmt=threads] [-snl] [-xp<pattern>]... [-i@list] [--] archive [items...]
//   ozip x [-o<folder>] [-i@list] [-mmt=threads] [-q<hex>] [--] archive
//   ozip t [-mmt=threads] [--] archive
//
// It prints what it does the way 7-Zip does, and exits with 7-Zip's codes, so that the
// app follows it as it follows 7-Zip. Exit code 100 means the archive is one the helper
// leaves to 7-Zip, and nothing was written.

Stop.install()
// The umask can only be read by setting it, for a moment, for the whole process: that is
// done here, while there is one thread, and not while another one makes a file.
_ = Platform.permissionMask
Trace.mark("started")

func usage() -> Never {
    Console.shared.line("usage: ozip a|x|t [switches] [--] archive [items...]")
    exit(ExitCode.usage)
}

func readList(_ path: String) -> [String] {
    guard let data = FileManager.default.contents(atPath: path) else {
        Console.shared.line("ERROR: cannot read the list \(path)")
        exit(ExitCode.usage)
    }
    return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
}

func hexBytes(_ text: Substring) -> [UInt8]? {
    guard text.count % 2 == 0 else { return nil }
    var result: [UInt8] = []
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
        result.append(byte)
        index = next
    }
    return result
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first, ["a", "x", "t"].contains(command) else { usage() }
arguments.removeFirst()

var level: Int32 = 6
var threads = Platform.processorCount
var storeLinks = false
var patterns: [String] = []
var lists: [String] = []
var destination: String?
var quarantine: [UInt8]?
var positional: [String] = []
var switchesEnded = false

for argument in arguments {
    if switchesEnded || !argument.hasPrefix("-") {
        positional.append(argument)
        continue
    }
    if argument == "--" {
        switchesEnded = true
    } else if argument.hasPrefix("-mx=") {
        guard let value = Int32(argument.dropFirst(4)), (0...9).contains(value) else { usage() }
        level = value
    } else if argument.hasPrefix("-mmt=") {
        guard let value = Int(argument.dropFirst(5)), value > 0 else { usage() }
        threads = value
    } else if argument == "-snl" {
        storeLinks = true
    } else if argument.hasPrefix("-xp") {
        let pattern = String(argument.dropFirst(3))
        if !pattern.isEmpty { patterns.append(pattern) }
    } else if argument.hasPrefix("-i@") {
        lists.append(String(argument.dropFirst(3)))
    } else if argument.hasPrefix("-o") {
        guard argument.count > 2 else { usage() }
        destination = String(argument.dropFirst(2))
    } else if argument.hasPrefix("-q") {
        guard let bytes = hexBytes(argument.dropFirst(2)) else { usage() }
        quarantine = bytes
    } else {
        usage()
    }
}
guard let archive = positional.first else { usage() }

switch command {
case "a":
    var options = CreateOptions()
    options.archive = archive
    options.sources = Array(positional.dropFirst()) + lists.flatMap(readList)
    options.level = level
    options.threads = threads
    options.storeLinks = storeLinks
    options.patterns = patterns
    guard !options.sources.isEmpty else { usage() }
    exit(Create.run(options))
default:
    var options = ExtractOptions()
    options.archive = archive
    options.threads = threads
    options.quarantine = quarantine
    if command == "x" {
        options.destination = destination ?? FileManager.default.currentDirectoryPath
    }
    if !lists.isEmpty {
        // A folder named with a slash at its end is the same folder.
        options.selection = Set(lists.flatMap(readList).map { name in
            var bytes = Array(name.utf8)
            while bytes.count > 1, bytes.last == 0x2F { bytes.removeLast() }
            return bytes
        })
    }
    exit(Extract.run(options))
}
