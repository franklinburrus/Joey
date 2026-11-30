import Foundation

public enum JoeyError: Error, LocalizedError {
    case invalid(String), dependency(String), failed(String)
    public var errorDescription: String? {
        switch self { case .invalid(let s), .dependency(let s), .failed(let s): return s }
    }
}

public enum Owner: String, Codable, CaseIterable, Sendable { case dub, taxstone }
public enum MediaKind: String, Codable, Sendable { case nativeVideo, audio }
public enum JobMode: String, Codable, CaseIterable, Sendable { case fullShow, highlights }
public enum TranscriptPolicy: String, Codable, Sendable { case assisted, modelIndependent }
public enum PlanningBasis: String, Codable, Sendable { case transcriptAssisted, deterministicTime }
public enum ProductionWorkflow: String, Codable, Sendable { case link, joeBudden, taxstoneLibrary }
public enum JobState: String, Codable, Sendable {
    case planned = "PLANNED", processing = "PROCESSING", qaPassed = "QA_PASSED"
    case filed = "FILED", completed = "COMPLETED", failed = "FAILED", cancelled = "CANCELLED"
}

public struct EvidenceFile: Codable, Equatable, Sendable {
    public var path: String
    public var sha256: String
    public var basis: String
    public init(path: String, sha256: String, basis: String) { self.path = path; self.sha256 = sha256; self.basis = basis }
    public func validate() throws {
        guard !basis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sha256.count == 64, try Integrity.sha256(URL(fileURLWithPath: path)) == sha256 else {
            throw JoeyError.dependency("Missing or changed evidence: \(path)")
        }
    }
}

public struct SurfaceCapability: Codable, Equatable, Sendable {
    public var platform: String
    public var account: String
    public var surface: String
    public var checkedAt: Date
    public var validUntil: Date
    public var maxDuration: Double
    public var maxBytes: Int64
    public var maxWidth: Int
    public var maxHeight: Int
    public var maxFPS: Double
    public var officialURLs: [String]
    public var accountEvidence: EvidenceFile
    public init(platform: String, account: String, surface: String, checkedAt: Date, validUntil: Date,
                maxDuration: Double, maxBytes: Int64, maxWidth: Int, maxHeight: Int, maxFPS: Double,
                officialURLs: [String], accountEvidence: EvidenceFile) {
        self.platform = platform;self.account = account;self.surface = surface
        self.checkedAt = checkedAt;self.validUntil = validUntil;self.maxDuration = maxDuration
        self.maxBytes = maxBytes;self.maxWidth = maxWidth;self.maxHeight = maxHeight;self.maxFPS = maxFPS
        self.officialURLs = officialURLs;self.accountEvidence = accountEvidence
    }
    public func validate(now: Date, requireCurrentEvidence: Bool = true) throws {
        let label = ["X", "Instagram"].contains(platform) ? platform : "Platform"
        let recovery = "Open Production Setup and verify the saved account and upload surface with current official limits and matching account evidence."
        guard ["X", "Instagram"].contains(platform), !account.isEmpty, !surface.isEmpty else {
            throw JoeyError.dependency("\(label) account or upload-surface identity is missing or invalid. \(recovery)")
        }
        guard validUntil > checkedAt,
              maxDuration.isFinite, maxDuration > 0, maxBytes > 0,
              maxWidth > 0, maxHeight > 0, maxFPS.isFinite, maxFPS >= 30, !officialURLs.isEmpty else {
            throw JoeyError.dependency("\(label) capability limits, dates or official sources are invalid. \(recovery)")
        }
        if requireCurrentEvidence {
            if checkedAt > now {
                throw JoeyError.dependency("\(label) capability checkedAt is in the future (\(ISO8601DateFormatter().string(from:checkedAt))). \(recovery)")
            }
            if validUntil <= now {
                throw JoeyError.dependency("\(label) capability evidence expired at \(ISO8601DateFormatter().string(from:validUntil)). \(recovery)")
            }
        }
        for raw in officialURLs {
            guard let u = URL(string: raw), u.scheme == "https", let host = u.host,
                  (platform == "X" ? ["help.x.com", "docs.x.com", "developer.x.com", "support.buffer.com"].contains(host)
                    : ["help.instagram.com", "developers.facebook.com", "www.facebook.com", "www.instagram.com", "support.buffer.com"].contains(host)) else {
                throw JoeyError.invalid("\(label) capability requires official platform or upload-surface sources. \(recovery)")
            }
        }
        if requireCurrentEvidence {
            guard !accountEvidence.basis.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  accountEvidence.sha256.count == 64 else {
                throw JoeyError.dependency("\(label) account evidence metadata is missing or invalid. \(recovery)")
            }
            let file = URL(fileURLWithPath:accountEvidence.path)
            guard FileManager.default.fileExists(atPath:file.path) else {
                throw JoeyError.dependency("\(label) account evidence file is missing. \(recovery)")
            }
            let hash: String
            do {hash = try Integrity.sha256(file)}
            catch {throw JoeyError.dependency("\(label) account evidence file cannot be read. \(recovery)")}
            guard hash == accountEvidence.sha256 else {
                throw JoeyError.dependency("\(label) account evidence SHA-256 changed. \(recovery)")
            }
        }
    }

    /// Renewable observations are not part of a media job's immutable contract.
    /// Account, upload surface and every technical limit remain identity-bound.
    var identityContract: SurfaceCapability {
        var copy = self
        copy.checkedAt = Date(timeIntervalSince1970:0);copy.validUntil = copy.checkedAt
        copy.officialURLs = []
        copy.accountEvidence = EvidenceFile(path:"",sha256:"",basis:"")
        return copy
    }

    /// A newer observation may establish broader limits while the job keeps
    /// its original account, surface and conservative technical contract.
    func renewingEvidence(from proposed: SurfaceCapability, requireCurrentEvidence: Bool) throws -> SurfaceCapability {
        let label = ["X", "Instagram"].contains(platform) ? platform : "Platform"
        let requirements = [
            (platform == proposed.platform, "platform identity differs"),
            (account == proposed.account, "saved account differs from the configured account"),
            (surface == proposed.surface, "saved upload surface differs from the configured surface"),
            (proposed.maxDuration >= maxDuration, "maxDuration requires \(maxDuration) seconds, current limit \(proposed.maxDuration) seconds"),
            (proposed.maxBytes >= maxBytes, "maxBytes requires \(maxBytes) bytes, current limit \(proposed.maxBytes) bytes"),
            (proposed.maxWidth >= maxWidth, "maxWidth requires \(maxWidth) pixels, current limit \(proposed.maxWidth) pixels"),
            (proposed.maxHeight >= maxHeight, "maxHeight requires \(maxHeight) pixels, current limit \(proposed.maxHeight) pixels"),
            (proposed.maxFPS >= maxFPS, "maxFPS requires \(maxFPS), current limit \(proposed.maxFPS)")
        ]
        let conflicts = requirements.filter {!$0.0}.map { $0.1 }
        guard conflicts.isEmpty else {
            throw JoeyError.invalid("\(label) capability mismatch. \(conflicts.joined(separator:". ")). Open Production Setup and restore evidence for the saved account, upload surface and required limits. Existing job and accepted clips are preserved.")
        }
        if proposed.checkedAt >= checkedAt, proposed != self {
            do {
                try proposed.validate(now:Date())
                var renewed = self
                renewed.checkedAt = proposed.checkedAt
                renewed.validUntil = proposed.validUntil
                renewed.officialURLs = proposed.officialURLs
                renewed.accountEvidence = proposed.accountEvidence
                return renewed
            } catch {if requireCurrentEvidence {throw error}}
        }
        try validate(now:Date(),requireCurrentEvidence:requireCurrentEvidence)
        return self
    }
}

public struct SharedProfile: Codable, Equatable, Sendable {
    public var x: SurfaceCapability?
    public var instagram: SurfaceCapability?
    public var width: Int
    public var height: Int
    // An explicit Drive-only Joe contract is not account capability evidence.
    // nil keeps every existing shared request's serialized identity unchanged.
    public var driveOnlyJoe: Bool?
    public static var joeBuddenDrive: SharedProfile {
        SharedProfile(x:nil,instagram:nil,width:1920,height:1080,driveOnlyJoe:true)
    }
    public var maxDuration: Double { driveOnlyJoe == true ? 607.3 : min(x?.maxDuration ?? 0, instagram?.maxDuration ?? 0) }
    public var maxBytes: Int64 { driveOnlyJoe == true ? 2_000_000_000 : min(x?.maxBytes ?? 0, instagram?.maxBytes ?? 0) }
    func outputProfile(for kind: MediaKind) throws -> SharedProfile {
        var output = self
        if kind == .nativeVideo, driveOnlyJoe != true {
            output.width = 1920;output.height = 1080
        }
        return try acceptedOutputProfile(width:output.width,height:output.height)
    }
    /// A saved acceptance may use an older supported canvas. Validate its own
    /// dimensions without applying the recipe selected for a new native render.
    func acceptedOutputProfile(width: Int, height: Int) throws -> SharedProfile {
        guard [(720,1280),(1080,1920),(1920,1080)].contains(where:{$0.0 == width && $0.1 == height}),
              driveOnlyJoe != true || (width == 1920 && height == 1080) else {
            throw JoeyError.dependency("Unsupported accepted canvas \(width)×\(height); existing media preserved")
        }
        var output = self;output.width = width;output.height = height
        // Validate the resolved canvas, not only the portrait selection stored
        // in the request. A native-video override cannot expand account limits.
        if driveOnlyJoe != true {
            guard let x, let instagram,
                  output.width <= min(x.maxWidth,instagram.maxWidth),
                  output.height <= min(x.maxHeight,instagram.maxHeight) else {
                throw JoeyError.dependency("Shared capability evidence does not support \(output.width)×\(output.height) output; existing media preserved")
            }
        }
        return output
    }
    public func validate(now: Date = Date(), requireCurrentEvidence: Bool = true) throws {
        if driveOnlyJoe == true {
            guard x == nil, instagram == nil, width == 1920, height == 1080 else {
                throw JoeyError.invalid("Joe Budden Drive exports require the explicit 1920×1080 local contract, without platform capability claims")
            }
            return
        }
        guard let x, let instagram else {throw JoeyError.dependency("Verified shared X/Instagram limits are missing")}
        try x.validate(now: now,requireCurrentEvidence:requireCurrentEvidence)
        try instagram.validate(now: now,requireCurrentEvidence:requireCurrentEvidence)
        guard x.platform == "X", instagram.platform == "Instagram",
              [(1080,1920),(720,1280)].contains(where: { $0.0 == width && $0.1 == height }),
              width <= min(x.maxWidth,instagram.maxWidth), height <= min(x.maxHeight,instagram.maxHeight) else {
            throw JoeyError.dependency("No compliant selected shared portrait profile")
        }
    }
    var identityContract: SharedProfile {
        var copy = self;copy.x = x?.identityContract;copy.instagram = instagram?.identityContract
        return copy
    }
    /// Refresh evidence only. A different account, surface or encoding contract
    /// requires an explicit new decision, never a silent resume or rerender.
    func renewingEvidence(from proposed: SharedProfile, requireCurrentEvidence: Bool = true) throws -> SharedProfile {
        guard width == proposed.width, height == proposed.height, driveOnlyJoe == proposed.driveOnlyJoe else {
            throw JoeyError.invalid("Saved export profile requires \(width)×\(height) and its original delivery mode. Production Setup selects \(proposed.width)×\(proposed.height) or a different delivery mode. Restore the saved profile before Resume. Existing job and accepted clips are preserved.")
        }
        if driveOnlyJoe == true {
            guard identityContract == proposed.identityContract else {
                throw JoeyError.invalid("Saved Drive-only profile changed. Restore the original Joe Budden Drive-only profile in Production Setup before Resume.")
            }
            try validate(requireCurrentEvidence:requireCurrentEvidence)
            return self
        }
        guard let x, let instagram, let proposedX = proposed.x, let proposedInstagram = proposed.instagram else {
            throw JoeyError.dependency("Saved or configured X/Instagram capability is missing. Open Production Setup and supply current evidence for both saved accounts and upload surfaces.")
        }
        var renewed = self
        renewed.x = try x.renewingEvidence(from:proposedX,requireCurrentEvidence:requireCurrentEvidence)
        renewed.instagram = try instagram.renewingEvidence(from:proposedInstagram,requireCurrentEvidence:requireCurrentEvidence)
        try renewed.validate(requireCurrentEvidence:requireCurrentEvidence)
        return renewed
    }
    public static func select(x: SurfaceCapability, instagram: SurfaceCapability, now: Date = Date()) throws -> SharedProfile {
        for (w,h) in [(1080,1920),(720,1280)] {
            let profile = SharedProfile(x: x, instagram: instagram, width: w, height: h)
            if (try? profile.validate(now: now)) != nil { return profile }
        }
        try x.validate(now: now); try instagram.validate(now: now)
        throw JoeyError.dependency("X and Instagram have no verified common 1080x1920 or 720x1280 profile")
    }
}

public struct TranscriptSegment: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
}
public struct Transcript: Codable, Equatable, Sendable {
    public var sourceID: String
    public var sourceSHA256: String
    public var duration: Double
    public var engine: String
    public var segments: [TranscriptSegment]
    public func validate(sourceID: String, sha256: String, duration: Double) throws {
        guard self.sourceID == sourceID, sourceSHA256 == sha256, abs(self.duration-duration) < 0.1,
              !engine.isEmpty, !segments.isEmpty else { throw JoeyError.invalid("Transcript is not bound to this complete source") }
        var previous = 0.0
        for (index, s) in segments.enumerated() {
            let reason: String?
            if !s.start.isFinite || !s.end.isFinite { reason = "non-finite timestamp" }
            else if s.start < previous { reason = "start precedes the previous segment start" }
            else if s.end < s.start { reason = "end precedes start" }
            else if s.end > duration + 0.1 { reason = "end exceeds source duration" }
            else if s.text.isEmpty { reason = "empty text" }
            else { reason = nil }
            if let reason {
                throw JoeyError.invalid("Invalid timestamped transcript at segment \(index + 1) (\(s.start)–\(s.end)s; source \(duration)s): \(reason)")
            }
            previous = s.start
        }
    }
}
public struct AdExclusion: Codable, Equatable, Sendable {
    public var interval: Interval
    public var evidence: String
    public var confidence: Double
}
public struct Artwork: Codable, Equatable, Sendable {
    public var owner: Owner
    public var sourceID: String?
    public var driveID: String
    public var file: EvidenceFile
}

public struct JobRequest: Codable, Equatable, Sendable {
    public var owner: Owner
    public var sourceID: String
    public var title: String
    public var episodeDate: String?
    public var dateEvidence: String?
    public var originalURL: String?
    public var localPath: String?
    public var authorizationBasis: String = ""
    public var archiveReference: String?
    public var archiveRootID: String?
    public var expectedDuration: Double?
    public var expectedSourceSHA256: String?
    public var taxstoneReuse: [TaxstoneReuseInput]?
    public var mode: JobMode = .fullShow
    public var requestedCount: Int?
    public var fixedIntervals: [Interval]?
    public var transcriptPath: String?
    // Optional to preserve the serialized identity of existing requests.
    // nil retains the original transcript-assisted behavior.
    public var transcriptPolicy: TranscriptPolicy?
    // nil preserves serialized identities and the existing ten-minute default.
    public var preferredDuration: Double?
    public var adExclusions: [AdExclusion] = []
    public var artwork: Artwork?
    public var profile: SharedProfile
    public var fileToDrive: Bool = true
    public var productionWorkflow: ProductionWorkflow?
    /// Historical completed-job readback needs the contract, not a new upload
    /// authorization. Fresh evidence remains mandatory before new operations.
    public func validate(requireCurrentCapability: Bool = true) throws {
        guard !sourceID.isEmpty, sourceID.count <= 180, !title.isEmpty,
              localPath != nil || originalURL != nil else { throw JoeyError.invalid("Source identity and an original source are required") }
        if let productionWorkflow {
            guard localPath == nil, let originalURL, fileToDrive, transcriptPolicy != .modelIndependent else {
                throw JoeyError.invalid("Production workflows require a source link, verified clip delivery and transcript-assisted processing")
            }
            if productionWorkflow == .taxstoneLibrary {
                guard owner == .taxstone, mode == .fullShow, let archiveReference,
                      originalURL == archiveReference, originalURL.hasPrefix("https://drive.google.com/file/d/"),
                      sourceID.hasPrefix("soundcloud:"), expectedSourceSHA256?.count == 64,
                      profile.driveOnlyJoe != true else {
                    throw JoeyError.invalid("Taxstone Library requires an identified, hash-bound archived original and shared profile")
                }
            } else {_ = try Acquisition.validateOriginalURL(originalURL)}
            if productionWorkflow == .joeBudden {
                guard owner == .dub, mode == .fullShow, profile.driveOnlyJoe == true,
                      SourceIdentitySuggestion.from(originalURL)?.hasPrefix("youtube:") == true else {
                    throw JoeyError.invalid("Joe Budden requires a YouTube source and the full-show Drive-only clipping workflow")
                }
            } else if profile.driveOnlyJoe == true {throw JoeyError.invalid("The Drive-only Joe profile cannot be used for DUB or Taxstone")}
        } else if profile.driveOnlyJoe == true {throw JoeyError.invalid("Drive-only export requires the Joe Budden workflow")}
        if taxstoneReuse != nil, productionWorkflow != .taxstoneLibrary {throw JoeyError.invalid("Legacy Taxstone reuse belongs only to the library workflow")}
        if episodeDate != nil, dateEvidence?.isEmpty != false { throw JoeyError.invalid("Episode date requires source evidence") }
        if let count = requestedCount, count <= 0 { throw JoeyError.invalid("Highlight count must be positive") }
        if mode == .fullShow, fixedIntervals != nil || requestedCount != nil { throw JoeyError.invalid("Fixed selections/count require explicit highlight mode") }
        if let seconds = preferredDuration, !seconds.isFinite || !(480...600).contains(seconds) || mode != .fullShow {
            throw JoeyError.invalid("Full-show preferred duration must be between 480 and 600 seconds")
        }
        if transcriptPolicy == .modelIndependent {
            guard localPath != nil, mode == .fullShow, adExclusions.isEmpty else {
                throw JoeyError.invalid("Model-independent processing requires a local full-show source with no requested exclusions")
            }
        }
        try profile.validate(requireCurrentEvidence:requireCurrentCapability)
    }
    func identityData(ignoringProfile: Bool = false) throws -> Data {
        var copy = self
        copy.profile = ignoringProfile ? .joeBuddenDrive : profile.identityContract
        // Changing Joe's archive must not create a second job for an existing
        // immutable source request. The saved job ID remains authoritative.
        if copy.productionWorkflow == .joeBudden {copy.archiveRootID = nil}
        return try Persistence.encoder.encode(copy)
    }
    func stableID() throws -> String {
        owner.rawValue + "-" + String(Integrity.textHash(String(decoding:try identityData(),as:UTF8.self)).prefix(24))
    }
}

public struct SourceClassificationProof: Codable, Equatable, Sendable {
    public var version: Int
    public var sourceSHA256: String
    public var decodedFrameCount: Int
    public var uniformFrameSHA256: String?

    func provesStaticVideo(sha256: String) -> Bool {
        version == 1 && sourceSHA256 == sha256 && decodedFrameCount > 0 &&
            uniformFrameSHA256?.count == 64 && uniformFrameSHA256!.allSatisfy {"0123456789abcdef".contains($0)}
    }
}

public struct SourceRecord: Codable, Equatable, Sendable {
    public var id: String
    public var owner: Owner
    public var title: String
    public var episodeDate: String?
    public var originalURL: String?
    public var path: String
    public var bytes: Int64
    public var sha256: String
    public var duration: Double
    public var width: Int
    public var height: Int
    public var fps: Double
    public var hasAudio: Bool
    public var kind: MediaKind
    public var streams: [StreamInfo]
    public var authorizationBasis: String
    public var archiveReference: String?
    public var classificationEvidence: String
    public var classificationProof: SourceClassificationProof? = nil
    /// Exact readback for the permanent Drive archive. Local cleanup must not
    /// infer archive identity from the URL alone.
    public var archiveReceipt: DriveReceipt? = nil
}

public struct ResolvedClipFailure: Codable, Equatable, Sendable {
    public var stage: String
    public var error: String
    public var resolvedAt: Date
}
public struct ClipRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: Int
    public var title: String
    public var intervals: [Interval]
    public var filename: String
    public var durationException: String?
    public var measuredDuration: Double?
    public var bytes: Int64?
    public var sha256: String?
    public var qa: QAReport?
    public var drive: DriveReceipt?
    public var failureStage: String?
    public var error: String?
    public var resolvedFailures: [ResolvedClipFailure]?
    public var expectedDuration: Double { intervals.reduce(0) { $0+$1.duration } }
}
public struct QAReport: Codable, Equatable, Sendable {
    public var checkedAt: Date
    public var checks: [String: String]
    public var outputSHA256: String
    public var passed: Bool
    public var limitations: [String]
    /// Historical QA already binds this framing check to outputSHA256. Retain
    /// its exact persisted format; older receipts without it require probing.
    var acceptedCanvas: (width: Int, height: Int)? {
        guard passed, let framing = checks["framing"],
              let marker = framing.range(of:" inside ",options:.backwards),
              framing.hasSuffix(", no quality-upscale claim") else {return nil}
        let dimensions = framing[marker.upperBound...].split(separator:",",maxSplits:1)[0].split(separator:"x")
        guard dimensions.count == 2, let width = Int(dimensions[0]),let height = Int(dimensions[1]) else {return nil}
        return (width,height)
    }
}
public struct DriveReceipt: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var parent: String
    public var bytes: Int64
    public var md5: String?
    public var sha256: String
    public var url: String
    public var permissions: [String]
    public var verifiedAt: Date
    public var destination: FilingDestination?
    public var permissionFingerprint: String?
}

enum PostDeliveryMediaOutcome: String, Codable, Sendable {
    case pending, removed, retained, absent
}

struct PostDeliveryMediaFile: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable {case sourceWorkingCopy, acceptedClip}
    var path: String
    var role: Role
    var driveID: String?
    var bytes: Int64?
    var sha256: String?
    var inode: UInt64?
    var device: Int32?
    var outcome: PostDeliveryMediaOutcome
    var reason: String
    var updatedAt: Date?
}

/// Prospective, per-job eviction intent. Missing on historical checkpoints so
/// installing or reopening a new build never sweeps old media.
struct PostDeliveryMediaCleanup: Codable, Equatable, Sendable {
    var version: Int = 1
    var jobID: String
    var sourceID: String
    var deliveryEvidenceSHA256: String
    var packageVerifiedAt: Date
    var directoryInode: UInt64
    var directoryDevice: Int32
    // Optional for existing intents, whose payloads all used the durable job directory.
    var mediaDirectoryInode: UInt64?
    var mediaDirectoryDevice: Int32?
    var files: [PostDeliveryMediaFile]
    var removedBytes: Int64 = 0
    var freeBytesBefore: Int64?
    var freeBytesAfter: Int64?
    var lastAttemptAt: Date?
    var completedAt: Date?
}

/// Taxstone keeps a separate register and schema from the DUB Master Link List.
/// Store the exact read-back rows so completion is bound to the accepted clip
/// bytes, source identity and provider row identities.
public enum TaxstoneRegisterContract {
    public static let spreadsheetID = "17vZSpWtTRoZxhdIP6JF_yxi2sfxSy3q9bNV3N_q5X4U"
    public static let tab = "Master"
    public static let headers = [
        "Clip #", "Derivative ID", "Friendly Title", "Episode", "Episode ID", "Episode Date",
        "Parent Source Drive File ID", "Source Filename", "Start", "End", "Duration",
        "Transcript Status", "Transcript Evidence / File ID", "Source Clip File ID",
        "Buffer Delivery File ID", "Buffer Delivery Link", "Technical Status", "Duplicate Status",
        "Title Status", "Manifest Status", "QA Status", "READY_FOR_BUFFER",
        "Review / Exception Reason", "Delivery Status", "Last Updated", "Run ID",
        "Control Center Job ID"
    ]
    public static let episodeIDColumn = 4
    public static let parentSourceColumn = 6
    public static let sourceFilenameColumn = 7
    public static let sourceClipIDColumn = 13
    public static let derivativeIDColumn = 1
    public static let runIDColumn = 25
    public static let jobIDColumn = 26

    public static func rowDigest(_ values: [String]) -> String {
        let data = (try? Persistence.encoder.encode(values)) ?? Data()
        return Integrity.textHash(String(decoding: data, as: UTF8.self))
    }

    public static func readbackDigest(_ rows: [TaxstoneRegisterRowReceipt]) -> String {
        let sorted = rows.sorted { $0.clipID < $1.clipID }
        let data = (try? Persistence.encoder.encode(sorted)) ?? Data()
        return Integrity.textHash(String(decoding: data, as: UTF8.self))
    }
}

public struct TaxstoneRegisterRowReceipt: Codable, Equatable, Sendable {
    public var clipID: Int
    public var rowNumber: Int
    public var driveID: String
    public var clipSHA256: String
    public var clipBytes: Int64
    public var values: [String]
    public var rowDigest: String
}

public struct TaxstoneRegisterEvidence: Codable, Equatable, Sendable {
    public var spreadsheetID: String
    public var tab: String
    public var sourceID: String
    public var sourceSHA256: String
    public var folderID: String
    public var schema: [String]
    public var rows: [TaxstoneRegisterRowReceipt]
    public var rowsReadBack: Int
    public var sourceRowsAfterWrite: Int
    public var readbackDigest: String
    public var observedAt: Date
    /// Historical register evidence can be adopted from a preserved external
    /// receipt. Its provenance must remain visible and bound after reopening.
    public var provenance: TaxstoneRegisterEvidenceProvenance?
}

public struct TaxstoneRegisterEvidenceProvenance: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case nativeReconciliation
        case adoptedExternalReadback
    }

    public var kind: Kind
    public var receiptSHA256: String?
    public var readbackSHA256: String?
    public var archiveSHA256: String?
    public var externalRunID: String?
    public var updatedRange: String?
    public var readbackRange: String?
    public var observedAt: Date?

    public static var nativeReconciliation: Self {
        Self(kind:.nativeReconciliation,receiptSHA256:nil,readbackSHA256:nil,archiveSHA256:nil,
            externalRunID:nil,updatedRange:nil,readbackRange:nil,observedAt:nil)
    }

    public var isWellFormed: Bool {
        switch kind {
        case .nativeReconciliation:
            return receiptSHA256 == nil && readbackSHA256 == nil && archiveSHA256 == nil &&
                externalRunID == nil && updatedRange == nil && readbackRange == nil && observedAt == nil
        case .adoptedExternalReadback:
            return [receiptSHA256,readbackSHA256,archiveSHA256].allSatisfy {
                guard let value = $0 else {return false}
                return value.count == 64 && value.allSatisfy {"0123456789abcdef".contains($0)}
            } && externalRunID?.isEmpty == false && updatedRange?.isEmpty == false &&
                readbackRange?.isEmpty == false && observedAt != nil
        }
    }
}

public struct JobRecord: Codable, Identifiable, Sendable {
    public var id: String
    public var request: JobRequest
    public var state: JobState = .planned
    public var stage = "intake"
    public var source: SourceRecord?
    public var transcript: Transcript?
    public var planningBasis: PlanningBasis?
    public var clips: [ClipRecord] = []
    public var exclusions: [AdExclusion] = []
    public var folderID: String?
    public var companions: [String: DriveReceipt] = [:]
    public var registerRows: [String] = []
    /// Separate Taxstone register evidence. Optional for backward-compatible
    /// decoding; missing evidence must not satisfy Taxstone completion.
    public var taxstoneRegisterEvidence: TaxstoneRegisterEvidence?
    /// Binds the reconciled plan and accepted QA to their immutable inputs.
    /// Absent on historical checkpoints, whose available manifests are checked
    /// during reopening without requiring a network connection or cache refill.
    public var acceptedPlanSHA256: String?
    /// A rejected historical completion retries its evidence reconciliation
    /// without entering processing or overwriting contradictory companions.
    public var completionReconciliationRequired: Bool?
    /// Records that the saved manifest/accepted plan passed before a
    /// register-only retry began. A missing value is conservative: validate
    /// the saved manifest before any reconciliation. The marker remains
    /// backward-compatible with older checkpoints.
    public var completionManifestValidated: Bool?
    /// Optional migration-safe receipt for the new prospective local-media
    /// cleanup policy. Historical jobs without it are never swept.
    var postDeliveryMediaCleanup: PostDeliveryMediaCleanup? = nil
    public var storageRequiredBytes: Int64?
    public var storageWarnings: [String]?
    public var error: String?
    public var updatedAt = Date()
    public var unavailableTranscriptFeatures: [String] {
        var missing: [String] = []
        if transcript == nil {missing.append("Complete source-bound transcript")}
        if transcript == nil || planningBasis == .deterministicTime {
            missing += ["Transcript-assisted sentence/topic boundaries", "Descriptive content titles", "Advertisement identification/removal"]
        }
        return missing
    }
    /// Saved delivery evidence must identify the accepted bytes in this job's
    /// episode folder. This does not perform a fresh provider readback.
    public var verifiedDriveClipCount: Int {
        guard let folderID, !folderID.isEmpty,let source,
              let destination = try? DestinationResolver.resolve(source:source,request:request,asset:.clip) else {return 0}
        return clips.filter {clip in
            guard let receipt = clip.drive, !receipt.id.isEmpty,
                  let hash = clip.sha256, !hash.isEmpty, let bytes = clip.bytes, bytes > 0 else {return false}
            return receipt.parent == folderID && receipt.destination == destination && receipt.name == clip.filename &&
                receipt.sha256 == hash && receipt.bytes == bytes &&
                clip.qa?.passed == true && clip.qa?.outputSHA256 == hash
        }.count
    }
    /// Shared completion evidence for recovery and presentation. The coordinator
    /// also checks current local bytes before reopening a completed checkpoint.
    private var hasBoundRegisterReceipts: Bool {
        let acceptedIDs = Set(clips.compactMap { $0.drive?.id })
        guard registerRows.count == clips.count, acceptedIDs.count == clips.count else {return false}
        var identities = Set<String>(), locations = Set<String>()
        for receipt in registerRows {
            // Preserve the writer's historical tab!row:DriveID representation.
            // Split from the right so legal punctuation in sheet names survives.
            guard let colon = receipt.lastIndex(of:":"),
                  let bang = receipt[..<colon].lastIndex(of:"!") else {return false}
            let tab = receipt[..<bang], rowText = receipt[receipt.index(after:bang)..<colon]
            let id = String(receipt[receipt.index(after:colon)...])
            guard !tab.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  rowText.allSatisfy({$0 >= "0" && $0 <= "9"}),
                  let row = Int(rowText), row >= 2, String(row) == rowText,
                  acceptedIDs.contains(id), identities.insert(id).inserted,
                  locations.insert(String(receipt[..<colon])).inserted else {return false}
        }
        return identities == acceptedIDs
    }

    private var hasBoundTaxstoneRegisterEvidence: Bool {
        guard request.owner == .taxstone, registerRows.isEmpty,
              let evidence = taxstoneRegisterEvidence,
              let provenance = evidence.provenance, provenance.isWellFormed,
              let source, let folderID,
              evidence.spreadsheetID == TaxstoneRegisterContract.spreadsheetID,
              evidence.tab == TaxstoneRegisterContract.tab,
              evidence.sourceID == source.id,
              evidence.sourceSHA256 == source.sha256,
              evidence.folderID == folderID,
              evidence.schema == TaxstoneRegisterContract.headers,
              evidence.rows.count == clips.count,
              evidence.rowsReadBack == clips.count,
              evidence.sourceRowsAfterWrite >= clips.count,
              evidence.readbackDigest == TaxstoneRegisterContract.readbackDigest(evidence.rows) else {return false}
        if provenance.kind == .adoptedExternalReadback && provenance.archiveSHA256 != source.sha256 {return false}
        let expectedEpisodeID = source.id.replacingOccurrences(of:"soundcloud:",with:"")
        let groupedRows = Dictionary(grouping:evidence.rows,by:\.clipID)
        guard groupedRows.count == clips.count, groupedRows.values.allSatisfy({$0.count == 1}),
              Set(evidence.rows.map(\.rowNumber)).count == clips.count,
              Set(evidence.rows.map(\.driveID)).count == clips.count,
              Set(evidence.rows.map { $0.values.indices.contains(TaxstoneRegisterContract.derivativeIDColumn) ? $0.values[TaxstoneRegisterContract.derivativeIDColumn] : "" }).count == clips.count,
              Set(evidence.rows.map { $0.values.indices.contains(0) ? $0.values[0] : "" }).count == clips.count else {return false}
        for clip in clips {
            guard let row = groupedRows[clip.id]?.first, row.rowNumber >= 2,
                  let drive = clip.drive, let hash = clip.sha256, let bytes = clip.bytes,
                  row.driveID == drive.id, row.clipSHA256 == hash, row.clipBytes == bytes,
                  row.values.count == TaxstoneRegisterContract.headers.count,
                  row.values[TaxstoneRegisterContract.episodeIDColumn] == expectedEpisodeID,
                  row.values[TaxstoneRegisterContract.sourceClipIDColumn] == drive.id,
                  row.values[TaxstoneRegisterContract.jobIDColumn] == id,
                  row.rowDigest == TaxstoneRegisterContract.rowDigest(row.values) else {return false}
            if provenance.kind == .nativeReconciliation {
                guard let expectedValues = try? Records.taxstoneRegisterValues(job:self,clip:clip),
                      row.values == expectedValues else {return false}
            } else if !Records.validatesAdoptedTaxstoneRegisterRow(job:self,clip:clip,values:row.values,
                                                                    externalRunID:provenance.externalRunID,
                                                                    observedAt:provenance.observedAt) {
                return false
            }
        }
        return true
    }

    /// All accepted package evidence except the owner-specific register. A
    /// completed checkpoint can use this predicate to reconcile a missing
    /// Taxstone receipt without rerendering or retranscribing accepted work.
    public var hasRequiredPackageEvidence: Bool {
        guard let source else {return false}
        let expected = Set(Records.companionNames(source:source))
        guard Set(companions.keys) == expected else {return false}
        return hasRequiredPackageEvidence(companionNames:expected)
    }

    /// Register-only recovery may have saved one final companion before the
    /// other final companion upload was interrupted. Accepted clips and
    /// non-final package inputs remain valid; both final companions must be
    /// regenerated and read back before completion.
    public var hasRequiredPackageEvidenceBeforeFinalCompanions: Bool {
        guard let source else {return false}
        let expected = Set(Records.companionNames(source:source))
        let final = Set(["clip_manifest.json","RECONCILE.md"])
        guard Set(companions.keys).subtracting(expected).isEmpty,
              expected.subtracting(final).isSubset(of:Set(companions.keys)) else {return false}
        return hasRequiredPackageEvidence(companionNames:expected.subtracting(final))
    }

    private func hasRequiredPackageEvidence(companionNames: Set<String>) -> Bool {
        guard !clips.isEmpty, unavailableTranscriptFeatures.isEmpty,
              (try? validateAcceptedPlan()) != nil,
              verifiedDriveClipCount == clips.count,let source,let folderID,
              let destination = try? DestinationResolver.resolve(source:source,request:request,asset:.clip),
              Set(clips.compactMap { $0.drive?.id }).count == clips.count,
              let transcript,
              (try? transcript.validate(sourceID:source.id,sha256:source.sha256,duration:source.duration)) != nil,
              companionNames.allSatisfy({companions[$0] != nil}) else {return false}
        let receipts = clips.compactMap(\.drive) + companionNames.compactMap {companions[$0]}
        return Set(receipts.map(\.id)).count == receipts.count && receipts.allSatisfy {
            !$0.id.isEmpty && $0.parent == folderID && $0.destination == destination &&
            $0.bytes > 0 && $0.sha256.count == 64 && $0.md5?.count == 32 &&
            !$0.permissions.isEmpty && $0.permissionFingerprint?.count == 64
        } && companionNames.allSatisfy {companions[$0]?.name == $0}
    }

    public var verifiedTaxstoneRegisterRowCount: Int {
        hasBoundTaxstoneRegisterEvidence ? (taxstoneRegisterEvidence?.rows.count ?? 0) : 0
    }

    public var hasRequiredCompletionEvidence: Bool {
        guard hasRequiredPackageEvidence else {return false}
        if request.owner == .taxstone {return hasBoundTaxstoneRegisterEvidence}
        return taxstoneRegisterEvidence == nil &&
            (!DestinationResolver.requiresDUBRegister(request) || hasBoundRegisterReceipts)
    }

    /// Validate the saved plan itself, independently of its receipt count.
    /// This accepts legitimate revised boundaries when their new QA is bound
    /// explicitly, rather than regenerating an old planner's preferred cuts.
    func validateAcceptedPlan() throws {
        guard let source, source.id == request.sourceID, source.owner == request.owner,
              source.sha256.count == 64, source.duration.isFinite, source.duration > 0,
              !clips.isEmpty, clips.map(\.id) == Array(1...clips.count),
              Set(clips.map(\.filename)).count == clips.count else {
            throw JoeyError.failed("Saved accepted plan has conflicting source, numbering or filenames")
        }
        try Media.validateSourceDuration(source.duration,expected:request.expectedDuration)
        var previousEnd = 0.0
        for clip in clips {
            guard !clip.filename.isEmpty, clip.filename == URL(fileURLWithPath:clip.filename).lastPathComponent,
                  !clip.intervals.isEmpty, clip.qa?.passed == true,
                  clip.qa?.outputSHA256 == clip.sha256, clip.sha256?.count == 64,
                  let bytes = clip.bytes, bytes > 0, bytes <= request.profile.maxBytes,
                  let measured = clip.measuredDuration else {
                throw JoeyError.failed("Saved accepted plan lacks matching clip and QA identities")
            }
            for interval in clip.intervals {
                guard interval.start.isFinite, interval.end.isFinite, interval.duration > 0,
                      interval.start >= previousEnd-Planning.tolerance,
                      interval.end <= source.duration+Planning.tolerance else {
                    throw JoeyError.failed("Saved accepted plan has invalid or overlapping source intervals")
                }
                previousEnd = interval.end
            }
            let expected = clip.expectedDuration + (request.productionWorkflow == .joeBudden ? 7.3 : 0)
            // Reopening uses the immutable saved hard limit. New encodes also
            // reserve DurationPolicy's current planning/Buffer margins, which
            // must not retroactively reject accepted historical 140s outputs.
            guard measured.isFinite, measured > 0,
                  measured <= request.profile.maxDuration+Planning.tolerance,
                  abs(measured-expected) <= DurationPolicy.encodingTolerance+Planning.tolerance else {
                throw JoeyError.failed("Saved measured duration conflicts with its accepted intervals or original hard limit")
            }
        }
        if request.mode == .fullShow {
            try Planning.validateCoverage(duration:source.duration,exclusions:exclusions.map(\.interval),clips:clips.map(\.intervals))
        } else {
            if let requested = request.requestedCount, requested != clips.count {
                throw JoeyError.failed("Saved highlights disagree with the explicit requested count")
            }
            if let fixed = request.fixedIntervals {
                guard clips.map(\.intervals) == fixed.map({[$0]}) else {
                    throw JoeyError.failed("Saved highlights disagree with the explicit intervals")
                }
            } else if let count = request.productionWorkflow == .link ? try Planning.highlightCount(duration:source.duration) : request.requestedCount,
                      clips.count != count {
                throw JoeyError.failed("Saved highlights do not contain every required selection")
            }
        }
        if let acceptedPlanSHA256, try acceptancePlanHash() != acceptedPlanSHA256 {
            throw JoeyError.failed("Saved source, profile, plan or QA changed after acceptance; reconcile preserved evidence")
        }
    }

    func acceptancePlanHash() throws -> String {
        guard let source else {throw JoeyError.failed("Cannot bind an absent source")}
        // Delivery metadata is renewable. The source, selected intervals,
        // technical contract, measured bytes and QA remain acceptance inputs.
        let binding = AcceptedPlanBinding(request:try request.identityData(),sourceID:source.id,
            sourceSHA256:source.sha256,sourceDuration:source.duration,sourceKind:source.kind,
            planningBasis:planningBasis,exclusions:exclusions,clips:clips.map { clip in
                var accepted = clip
                accepted.drive = nil;accepted.failureStage = nil;accepted.error = nil;accepted.resolvedFailures = nil
                return accepted
            })
        return Integrity.textHash(String(decoding:try Persistence.encoder.encode(binding),as:UTF8.self))
    }
    public var resumesAutomatically: Bool {
        completionReconciliationRequired != true && (state == .processing || state == .planned || state == .filed ||
        (state == .qaPassed && request.fileToDrive && unavailableTranscriptFeatures.isEmpty))
    }
}

private struct AcceptedPlanBinding: Encodable {
    let request: Data
    let sourceID: String
    let sourceSHA256: String
    let sourceDuration: Double
    let sourceKind: MediaKind
    let planningBasis: PlanningBasis?
    let exclusions: [AdExclusion]
    let clips: [ClipRecord]
}
