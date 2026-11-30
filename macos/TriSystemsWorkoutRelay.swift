import CryptoKit
import Darwin
import Foundation
import WorkoutKit

private let originAttribute = "com.apple.metadata:kMDItemWhereFroms"
private let receiptAttribute = "org.trisystems.workout-relay.sha256"
private let maxWorkoutBytes = 4 * 1024 * 1024
private let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
private let fileFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

private struct SystemError: Error, CustomStringConvertible {
    let operation: String
    let code: Int32

    init(_ operation: String, code: Int32 = errno) {
        self.operation = operation
        self.code = code
    }

    var description: String { "\(operation): \(String(cString: strerror(code)))" }
}

private let usage = """
Usage: TriSystemsWorkoutRelay [--downloads DIR] [--destination DIR]
Copies verified Firefox and Google Chrome TriSystems .workout exports to iCloud Drive/TriSystems.
Defaults to ~/Downloads and ~/Library/Mobile Documents/com~apple~CloudDocs/TriSystems.
Exit status: 0 on success, 1 on a filesystem or delivery error, 2 for invalid arguments.
"""

private func attribute(_ fd: Int32, _ name: String, limit: Int) throws -> Data? {
    var buffer = Data(count: limit)
    let size = buffer.withUnsafeMutableBytes {
        fgetxattr(fd, name, $0.baseAddress, $0.count, 0, 0)
    }
    if size >= 0 { return buffer.prefix(size) }
    if errno == ENOATTR || errno == ERANGE { return nil }
    throw SystemError("reading \(name)")
}

private func isTriSystemsExport(_ fd: Int32) throws -> Bool {
    guard let data = try attribute(fd, originAttribute, limit: 16 * 1024),
          data.starts(with: "bplist00".utf8),
          let urls = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String],
          let source = urls.first else { return false }

    // Chrome records just the page origin for a Blob download on macOS.
    // A TriSystems URL appearing only as a referrer is never sufficient.
    if urls == ["https://app.trisystems.ru/"] {
        guard let quarantine = try attribute(fd, "com.apple.quarantine", limit: 4096),
              let record = String(data: quarantine, encoding: .utf8) else { return false }
        let fields = record.split(separator: ";", omittingEmptySubsequences: false)
        return fields.count >= 3 && fields[2] == "Chrome"
    }

    // Firefox records the Blob URL itself as the first source.
    guard source.hasPrefix("blob:https://app.trisystems.ru/"),
          let url = URLComponents(string: String(source.dropFirst("blob:".count))),
          url.scheme == "https", url.host == "app.trisystems.ru",
          url.user == nil, url.password == nil, url.port == nil,
          url.path.count > 1, url.query == nil, url.fragment == nil
    else { return false }
    return true
}

private func fileStatus(_ fd: Int32) throws -> stat {
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw SystemError("examining file") }
    return info
}

private func isRegular(_ info: stat) -> Bool {
    info.st_mode & S_IFMT == S_IFREG
}

private func readWorkout(_ fd: Int32) throws -> Data? {
    let before = try fileStatus(fd)
    guard isRegular(before), before.st_size > 0, before.st_size <= maxWorkoutBytes else {
        return nil
    }

    var data = Data()
    data.reserveCapacity(Int(before.st_size))
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while data.count <= maxWorkoutBytes {
        let size = buffer.withUnsafeMutableBytes {
            Darwin.read(fd, $0.baseAddress, $0.count)
        }
        if size < 0 {
            if errno == EINTR { continue }
            throw SystemError("reading workout")
        }
        if size == 0 {
            let after = try fileStatus(fd)
            guard data.count == before.st_size, after.st_size == before.st_size,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
            else { return nil }
            return data
        }
        data.append(contentsOf: buffer.prefix(size))
    }
    return nil
}

private func workoutName(_ data: Data) -> String? {
    guard let plan = try? WorkoutPlan(from: data),
          case let .custom(workout) = plan.workout else { return nil }
    let unsafe = CharacterSet.controlCharacters.union(.newlines)
        .union(CharacterSet(charactersIn: "/:\\"))
    let title = (workout.displayName ?? "").precomposedStringWithCanonicalMapping
        .components(separatedBy: unsafe).joined(separator: " ")
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    var bounded = ""
    var bytes = 0
    for character in title {
        let size = String(character).utf8.count
        guard bytes + size <= 120 else { break }
        bounded.append(character)
        bytes += size
    }
    return bounded.isEmpty ? "TriSystems Workout" : bounded
}

private enum DestinationEntry {
    case missing
    case identical
    case occupied
}

private func destinationEntry(_ directory: Int32, _ name: String, _ data: Data) throws -> DestinationEntry {
    var info = stat()
    if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
        if errno == ENOENT { return .missing }
        throw SystemError("examining destination file")
    }
    guard isRegular(info), info.st_size == data.count else { return .occupied }
    let fd = openat(directory, name, fileFlags)
    if fd < 0 {
        if errno == ENOENT { return .missing }
        if errno == ELOOP { return .occupied }
        throw SystemError("opening destination file")
    }
    defer { close(fd) }
    return try readWorkout(fd) == data ? .identical : .occupied
}

private func publish(_ data: Data, in directory: Int32, as name: String) throws -> Bool {
    let staging = ".trisystems-relay-\(UUID().uuidString).tmp"
    let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw SystemError("creating temporary destination file") }
    defer {
        close(fd)
        _ = unlinkat(directory, staging, 0)
    }

    try data.withUnsafeBytes { bytes in
        guard let start = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let written = Darwin.write(fd, start.advanced(by: offset), bytes.count - offset)
            if written < 0 && errno == EINTR { continue }
            if written <= 0 { throw SystemError("writing temporary destination file", code: written == 0 ? EIO : errno) }
            offset += written
        }
    }
    guard fsync(fd) == 0 else { throw SystemError("syncing temporary destination file") }
    if renameatx_np(directory, staging, directory, name, UInt32(RENAME_EXCL)) == 0 { return true }
    if errno == EEXIST { return false }
    throw SystemError("publishing destination file")
}

private func deliver(_ data: Data, title: String, digest: String, in directory: Int32) throws -> String? {
    let primary = "\(title).workout"
    let versioned = "\(title) (\(digest)).workout"
    // A previous version may have used the digest filename before the primary was removed.
    if try destinationEntry(directory, versioned, data) == .identical { return nil }

    for name in [primary, versioned] {
        for _ in 0..<3 {
            switch try destinationEntry(directory, name, data) {
            case .identical: return nil
            case .occupied: break
            case .missing:
                if try publish(data, in: directory, as: name) { return name }
                continue
            }
            break
        }
    }
    throw SystemError("all destination names are occupied", code: EEXIST)
}

private func openDestination(_ path: URL) throws -> Int32 {
    let parentPath = path.deletingLastPathComponent().path
    // macOS exposes /tmp and /var as aliases for directories below /private.
    var components = parentPath.split(separator: "/").map(String.init)
    if let first = components.first, ["tmp", "var"].contains(first) {
        components.insert("private", at: 0)
    }
    var parent = open("/", directoryFlags)
    guard parent >= 0 else { throw SystemError("opening filesystem root") }
    defer { close(parent) }
    for component in components {
        let child = openat(parent, component, directoryFlags)
        guard child >= 0 else {
            throw SystemError("opening destination parent \(parentPath.debugDescription)")
        }
        close(parent)
        parent = child
    }

    let name = path.lastPathComponent
    if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST {
        throw SystemError("creating destination directory")
    }
    let fd = openat(parent, name, directoryFlags)
    guard fd >= 0 else { throw SystemError("opening destination directory") }
    return fd
}

private struct Output {
    private var copies = 0
    private var errors = 0

    mutating func log(_ message: String, error: Bool = false) {
        if error { errors += 1 } else { copies += 1 }
        guard (error ? errors : copies) <= 10 else { return }
        let handle = error ? FileHandle.standardError : FileHandle.standardOutput
        handle.write(Data((String(message.prefix(500)) + "\n").utf8))
    }

    func finish() {
        if copies > 10 { print("\(copies - 10) additional copies") }
        if errors > 10 {
            FileHandle.standardError.write(Data("\(errors - 10) additional errors\n".utf8))
        }
    }
}

@available(macOS 15.0, *)
private func relay(downloads: URL, destination: URL) throws -> Bool {
    let source = open(downloads.path, directoryFlags)
    guard source >= 0 else { throw SystemError("opening downloads directory \(downloads.path.debugDescription)") }
    defer { close(source) }

    let names = try FileManager.default.contentsOfDirectory(atPath: downloads.path)
    var output = Output()
    var destinationFD: Int32?
    var destinationError: Error?
    defer {
        if let destinationFD { close(destinationFD) }
        output.finish()
    }

    var succeeded = true
    for name in names.sorted() where name.hasPrefix("TriSystems - ") && name.hasSuffix(".workout") {
        var info = stat()
        if fstatat(source, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { continue }
            output.log("\(name.debugDescription): \(SystemError("examining candidate"))", error: true)
            succeeded = false
            continue
        }
        guard isRegular(info) else { continue }
        let sourceFD = openat(source, name, fileFlags)
        if sourceFD < 0 {
            if errno == ENOENT || errno == ELOOP { continue }
            output.log("\(name.debugDescription): \(SystemError("opening candidate"))", error: true)
            succeeded = false
            continue
        }
        defer { close(sourceFD) }

        do {
            guard isRegular(try fileStatus(sourceFD)), try isTriSystemsExport(sourceFD),
                  let data = try readWorkout(sourceFD) else { continue }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let receipt = Data(digest.utf8)
            guard try attribute(sourceFD, receiptAttribute, limit: receipt.count) != receipt,
                  let title = workoutName(data) else { continue }

            if let destinationError { throw destinationError }
            let target: Int32
            if let destinationFD {
                target = destinationFD
            } else {
                do {
                    target = try openDestination(destination)
                    destinationFD = target
                } catch {
                    destinationError = error
                    throw error
                }
            }
            if let delivered = try deliver(data, title: title, digest: digest, in: target) {
                output.log("Copied \(delivered.debugDescription)")
            }
            let marked = receipt.withUnsafeBytes {
                fsetxattr(sourceFD, receiptAttribute, $0.baseAddress, $0.count, 0, 0)
            }
            guard marked == 0 else { throw SystemError("recording successful delivery on source") }
        } catch {
            output.log("\(name.debugDescription): \(error)", error: true)
            succeeded = false
        }
    }
    return succeeded
}

private func main() -> Int32 {
    var options: [String: String] = [:]
    var arguments = ArraySlice(CommandLine.arguments.dropFirst())
    if arguments == ["--help"] {
        print(usage)
        return 0
    }
    while let option = arguments.popFirst() {
        guard ["--downloads", "--destination"].contains(option), options[option] == nil,
              let value = arguments.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
            FileHandle.standardError.write(Data(("Invalid arguments.\n" + usage + "\n").utf8))
            return 2
        }
        options[option] = value
    }

    let home = FileManager.default.homeDirectoryForCurrentUser
    let downloads = options["--downloads"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent("Downloads")
    let destination = options["--destination"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/TriSystems")
    do {
        if #available(macOS 15.0, *) {
            return try relay(downloads: downloads.standardizedFileURL, destination: destination.standardizedFileURL) ? 0 : 1
        }
        throw SystemError("macOS 15 or later is required", code: ENOTSUP)
    } catch {
        FileHandle.standardError.write(Data(("TriSystems workout relay: " + String(String(describing: error).prefix(500)) + "\n").utf8))
        return 1
    }
}

exit(main())
