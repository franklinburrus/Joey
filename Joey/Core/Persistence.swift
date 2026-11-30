import Foundation
import CryptoKit
import Darwin

public enum Integrity {
    public static func sha256(_ url: URL) throws -> String { try digest(url, md5: false) }
    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
    }
    public static func md5(_ url: URL) throws -> String { try digest(url, md5: true) }
    private static func digest(_ url: URL, md5: Bool) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var sha = SHA256(); var md = Insecure.MD5()
        while true {
            // FileHandle can autorelease each read buffer. Drain it per chunk
            // so hashing an original does not retain the whole file in memory.
            let finished = try autoreleasepool {
                guard let data = try handle.read(upToCount:1024*1024), !data.isEmpty else {return true}
                if md5 {md.update(data:data)} else {sha.update(data:data)}
                return false
            }
            if finished {break}
        }
        return (md5 ? Array(md.finalize()) : Array(sha.finalize())).map { String(format:"%02x",$0) }.joined()
    }
    public static func textHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
public enum Persistence {
    public static var encoder: JSONEncoder {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]; e.dateEncodingStrategy = .iso8601; return e
    }
    public static var decoder: JSONDecoder {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }
    public static func save<T: Encodable>(_ value: T, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try encoder.encode(value)
        // Foundation's .atomic may stage under NSTemporaryDirectory(), outside a task sandbox.
        let temporary = atomicReplacementURL(for: url, identifier: UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError() }
        var openDescriptor = true
        var temporaryExists = true
        defer {
            if openDescriptor { _ = close(fd) }
            if temporaryExists { _ = unlink(temporary.path) }
        }
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) throws in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                guard written > 0 else { throw POSIXError(.EIO) }
                offset += written
            }
        }
        guard fsync(fd) == 0 else { throw posixError() }
        guard close(fd) == 0 else {
            openDescriptor = false
            throw posixError()
        }
        openDescriptor = false
        guard rename(temporary.path, url.path) == 0 else { throw posixError() }
        temporaryExists = false
        // Durability of the atomic rename also requires the parent directory.
        let dirFd = open(directory.path, O_RDONLY); if dirFd >= 0 { _ = fsync(dirFd); close(dirFd) }
    }
    static func atomicReplacementURL(for url: URL, identifier: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(identifier).tmp")
    }
    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    public static func load<T: Decodable>(_ url: URL) throws -> T { try decoder.decode(T.self, from: Data(contentsOf: url)) }
    public static func safeName(_ text: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:\0").union(.controlCharacters)
        let parts = text.components(separatedBy: illegal).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return String((parts.isEmpty ? "Untitled" : parts).prefix(90))
    }
    public static let scratchMountPoint = URL(fileURLWithPath: "/Volumes/Scratch", isDirectory: true)
    public static let scratchWorkspaceRoot = URL(fileURLWithPath: "/Volumes/Scratch/joey", isDirectory: true)
    public static var scratchDirectory: URL { scratchWorkspaceRoot.appendingPathComponent("scratch", isDirectory: true) }
    public static var rendersDirectory: URL { scratchWorkspaceRoot.appendingPathComponent("renders", isDirectory: true) }
    public static var tmpDirectory: URL { scratchWorkspaceRoot.appendingPathComponent("tmp", isDirectory: true) }

    public static func isScratchMounted(_ mountURL: URL = scratchMountPoint) -> Bool {
        var mountStat = stat()
        var parentStat = stat()
        let parentPath = mountURL.deletingLastPathComponent().path
        guard lstat(mountURL.path, &mountStat) == 0,
              (mountStat.st_mode & S_IFMT) == S_IFDIR,
              lstat(parentPath, &parentStat) == 0 else {
            return false
        }
        return mountStat.st_dev != parentStat.st_dev
    }

    static func checkedScratchRoot() throws -> URL {
        guard isScratchMounted() else {
            throw JoeyError.dependency("External media scratch volume /Volumes/Scratch is not mounted")
        }
        return try StorageManager.ensureDirectory(below:scratchMountPoint,components:["joey"])
    }

    public static func requireScratchWorkspace() throws -> (scratch: URL, renders: URL, tmp: URL) {
        let root = try checkedScratchRoot()
        return (try StorageManager.ensureDirectory(below:root,components:["scratch"]),
                try StorageManager.ensureDirectory(below:root,components:["renders"]),
                try StorageManager.ensureDirectory(below:root,components:["tmp"]))
    }

    public static func shouldUseScratchWorkspace(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isRunningTests: Bool = (NSClassFromString("XCTestCase") != nil)
    ) -> Bool {
        if environment["JOEY_USE_SCRATCH_SSD"] == "1" { return true }
        if isRunningTests || environment["XCTestConfigurationFilePath"] != nil { return false }
        return true
    }

    private static func activeWorkDirectory(_ name: String, fallback: URL, environment: [String:String], isRunningTests: Bool) throws -> URL {
        if let media = StorageManager.jobMediaDirectory {
            if media.path.hasPrefix(scratchWorkspaceRoot.path+"/") {_ = try checkedScratchRoot()}
            return try StorageManager.ensureDirectory(below:media,components:[name])
        }
        if StorageManager.processingRoot == nil, environment["JOEY_APP_SUPPORT_ROOT"] == nil,
           shouldUseScratchWorkspace(environment:environment,isRunningTests:isRunningTests) {
            return try StorageManager.ensureDirectory(below:checkedScratchRoot(),components:[name])
        }
        return fallback
    }

    public static func activeTemporaryDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isRunningTests: Bool = (NSClassFromString("XCTestCase") != nil)
    ) throws -> URL {
        try activeWorkDirectory("tmp",fallback:FileManager.default.temporaryDirectory,environment:environment,isRunningTests:isRunningTests)
    }

    public static func activeRendersDirectory(
        fallback: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isRunningTests: Bool = (NSClassFromString("XCTestCase") != nil)
    ) throws -> URL {
        try activeWorkDirectory("renders",fallback:fallback,environment:environment,isRunningTests:isRunningTests)
    }

    public static var defaultRoot: URL {
        let environment = ProcessInfo.processInfo.environment
        return defaultRoot(environment:environment,homeDirectory:FileManager.default.homeDirectoryForCurrentUser)
    }
    static func defaultRoot(environment: [String:String], homeDirectory: URL) -> URL {
        let normalRoot = homeDirectory.appendingPathComponent("Library/Application Support/Joey Native",isDirectory:true)
        guard let override = environment["JOEY_APP_SUPPORT_ROOT"] else {return normalRoot}
        let components = override.split(separator:"/",omittingEmptySubsequences:false)
        guard override.hasPrefix("/"), !components.contains(".."), !override.contains("\n") else {
            // Invalid preview configuration must fail closed; never fall back to
            // the account's production Application Support directory.
            return URL(fileURLWithPath:"/dev/null/joey-invalid-app-support-root",isDirectory:true)
        }
        return URL(fileURLWithPath:override,isDirectory:true).standardizedFileURL
    }
    public static func checkDisk(at url: URL, requiredBytes: Int64) throws {
        try StorageManager.checkCapacity(at:url,requiredBytes:requiredBytes)
    }
}
public final class ProcessingLock {
    private var fd: Int32 = -1
    public let directory: URL
    public init(directory: URL, name: String = "processing.lock", shared: Bool = false) throws {
        self.directory = directory
        fd = open(directory.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw JoeyError.failed("Cannot open processing lock") }
        guard flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else { close(fd); fd = -1; throw JoeyError.dependency("Another Joey process is processing this library") }
    }
    deinit { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
}

/// Queue visibility and dispatch intent are separate from immutable media and
/// delivery checkpoints. All writers merge under the same cross-process lock.
public enum JobQueue {
    public static func removedIDs(root: URL) throws -> Set<String> {
        let url = root.appendingPathComponent("job-queue.json")
        guard FileManager.default.fileExists(atPath:url.path) else {return []}
        let values = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isRegularFile == true,values.isSymbolicLink != true else {
            throw JoeyError.dependency("Saved queue disposition cannot be read safely. Restore job-queue.json before processing; job files are preserved.")
        }
        return try Persistence.load(url)
    }
    public static func setRemoved(_ ids: Set<String>, removed: Bool, root: URL) throws {
        let lock = try ProcessingLock(directory:root,name:"job-queue.lock")
        defer {withExtendedLifetime(lock) {}}
        var saved = try removedIDs(root:root)
        if removed {saved.formUnion(ids)} else {saved.subtract(ids)}
        try Persistence.save(saved.sorted(),to:root.appendingPathComponent("job-queue.json"))
    }
}
