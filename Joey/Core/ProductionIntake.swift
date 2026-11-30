import Foundation

public enum LinkContent: String, Codable, CaseIterable, Sendable {case dub, taxstone, joeBudden}

public enum ProductionIntake {
    /// Reuse the immutable contract before mutable provider metadata can create
    /// a second identity. Manual and email intake share this reconciliation.
    public static func existingRequest(for raw: String, content: LinkContent, mode: JobMode,
                                       requests: [JobRequest], archive: String? = nil,
                                       archiveRoot: String? = nil, transcript: String? = nil,
                                       sharedProfile: SharedProfile? = nil) throws -> JobRequest? {
        let url = try Acquisition.validateOriginalURL(raw)
        guard let sourceID = SourceIdentitySuggestion.from(url.absoluteString) else {
            throw JoeyError.invalid("Unsupported source identity")
        }
        let matches = requests.filter { request in
            let joe = request.productionWorkflow == .joeBudden
            return request.sourceID == sourceID && request.owner == (content == .taxstone ? .taxstone : .dub) &&
                (request.productionWorkflow == .link || joe) &&
                request.mode == (content == .joeBudden || joe ? .fullShow : mode) &&
                (content != .joeBudden || joe) &&
                request.fixedIntervals == nil && request.requestedCount == nil && request.adExclusions.isEmpty &&
                request.preferredDuration == nil && request.transcriptPolicy == nil &&
                request.localPath == nil && request.expectedSourceSHA256 == nil &&
                request.artwork == nil && request.taxstoneReuse == nil &&
                (joe || sharedProfile == nil || request.profile.identityContract == sharedProfile?.identityContract) &&
                (archive == nil || request.archiveReference == archive) &&
                (joe || (request.archiveRootID ?? "") == (archiveRoot ?? "")) &&
                (transcript == nil || request.transcriptPath == transcript) &&
                request.originalURL.flatMap(SourceIdentitySuggestion.from) == sourceID
        }
        guard matches.count <= 1 else {
            throw JoeyError.dependency("Multiple existing source contracts match; select the existing job instead of creating another")
        }
        return matches.first
    }

    /// Repeat ordinary link adoption while the coordinator owns the processing
    /// lock. Provider title/date/duration are discovery metadata, not permission
    /// to create a second job. Explicit selections and account contracts remain
    /// distinct, and a frozen request never uses this admission path.
    static func existingRequest(matching proposed: JobRequest, requests: [JobRequest]) throws -> JobRequest? {
        guard [.link, .joeBudden].contains(proposed.productionWorkflow),
              let url = proposed.originalURL, proposed.localPath == nil,
              proposed.fixedIntervals == nil, proposed.requestedCount == nil,
              proposed.adExclusions.isEmpty, proposed.preferredDuration == nil,
              proposed.transcriptPolicy == nil, proposed.taxstoneReuse == nil,
              proposed.expectedSourceSHA256 == nil, proposed.artwork == nil else {return nil}
        let content: LinkContent = proposed.productionWorkflow == .joeBudden ? .joeBudden :
            (proposed.owner == .taxstone ? .taxstone : .dub)
        return try existingRequest(for:url,content:content,mode:proposed.mode,
            requests:requests.filter {$0.productionWorkflow == proposed.productionWorkflow},
            archive:proposed.archiveReference,archiveRoot:proposed.archiveRootID,
            transcript:proposed.transcriptPath,sharedProfile:proposed.profile)
    }

    public static func request(source: DiscoveredSource, content: LinkContent, mode: JobMode,
                               sharedProfile: SharedProfile?, archive: String? = nil,
                               archiveRoot: String? = nil, transcript: String? = nil) throws -> JobRequest {
        let joe = content == .joeBudden || source.channelID == SourceDiscovery.joeChannelID
        if joe {
            guard content != .taxstone, source.channelID == SourceDiscovery.joeChannelID,
                  source.episodeNumber != nil, source.id.hasPrefix("youtube:") else {
                throw JoeyError.invalid("Select a numbered full episode from Joe Budden TV on YouTube")
            }
        }
        guard let profile = joe ? SharedProfile.joeBuddenDrive : sharedProfile else {
            throw JoeyError.dependency("Set up the shared X/Instagram export limits in Settings")
        }
        let request = JobRequest(owner:content == .taxstone ? .taxstone:.dub,sourceID:source.id,title:source.title,
            episodeDate:source.episodeDate,dateEvidence:source.episodeDate == nil ? nil:"Original provider upload_date for "+source.url,
            originalURL:source.url,authorizationBasis:"User-initiated Joey link workflow; no separate authorization form",
            archiveReference:archive,archiveRootID:joe ? nil:archiveRoot,
            expectedDuration:source.duration,mode:joe ? .fullShow:mode,transcriptPath:transcript,
            profile:profile,fileToDrive:true,productionWorkflow:joe ? .joeBudden:.link)
        try request.validate();return request
    }
}

/// A small checkpoint for opt-in, app-session automation. Media job state
/// remains solely in the existing coordinator and job checkpoints.
public struct JoeAutomationState: Codable, Sendable {
    public var enabled = false
    public var afterEpisode: Int?
    public var lastCheckedAt: Date?
    public var queue: [DiscoveredSource] = []
    /// Preserve the successor when an attempted episode completes and leaves the queue.
    public var nextInterleavedEpisodeID: String?
    public var lastAttemptedEpisodeID: String?
    public var lastError: String?
    /// Discovery failures use a concise action message while retaining the
    /// provider detail for diagnostics. Queue and processing errors stay in
    /// `lastError`.
    public var lastCheckError: String?
    public var lastCheckDiagnostic: String?
    public init() {}

    public mutating func enable(after latest: DiscoveredSource?) throws {
        // This is the activation baseline, never a completion watermark:
        // a later completed episode must not hide an earlier missing episode.
        if afterEpisode == nil {
            guard let latest, latest.channelID == SourceDiscovery.joeChannelID,
                  let number = latest.episodeNumber else {
                throw JoeyError.invalid("Check the official numbered episodes before enabling automation")
            }
            afterEpisode = number
        }
        enabled = true
        lastError = nil
    }

    public mutating func reconcile(_ episodes: [DiscoveredSource], completed: Set<String>, now: Date = Date()) {
        lastCheckedAt = now
        guard enabled, let baseline = afterEpisode else {return}
        queue.removeAll {completed.contains($0.id)}
        var known = Set(queue.map(\.id))
        for episode in episodes where episode.channelID == SourceDiscovery.joeChannelID && (episode.episodeNumber ?? 0) > baseline {
            if !completed.contains(episode.id), known.insert(episode.id).inserted {queue.append(episode)}
        }
        queue.sort {($0.episodeNumber ?? 0, $0.id) < ($1.episodeNumber ?? 0, $1.id)}
    }
}
