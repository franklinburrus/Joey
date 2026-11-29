import Foundation
import Darwin

/// The coordinator owns recovery and sequencing; provider adapters own current
/// readback. Tests can replace this boundary without reaching live accounts.
protocol CoordinatorDelivery: TaxstoneReuseProvider, Sendable {
    func archive(source: SourceRecord, request: JobRequest) async throws -> DriveReceipt
    func episodeFolder(source: SourceRecord, request: JobRequest, jobID: String, existingFolderID: String?, intentURL: URL) async throws -> String
    func upload(_ local: URL, name: String?, parent: String, destination: FilingDestination, replaceCompanion: Bool) async throws -> DriveReceipt
    func resolveArtwork(source: SourceRecord, configuration: Configuration, root: URL) async throws -> Artwork
    func reconcileRegister(job: JobRecord, tab: String) async throws -> [String]
    func reconcileTaxstoneRegister(job: JobRecord) async throws -> TaxstoneRegisterEvidence
    func verifyPackage(job: JobRecord, directory: URL) async throws
}
extension DriveDelivery: CoordinatorDelivery {}

extension CoordinatorDelivery {
    func reconcileTaxstoneRegister(job: JobRecord) async throws -> TaxstoneRegisterEvidence {
        throw JoeyError.dependency("Native Taxstone register adapter unavailable; no completion evidence created")
    }
}

public struct CheckpointFailure: Identifiable, Sendable {
    public enum Kind: Sendable {case missing, unreadable, malformed, identityMismatch}
    public let directoryID: String
    public let kind: Kind
    public var id: String {directoryID}
    public var message: String {
        let reason: String
        switch kind {
        case .missing: reason = "The checkpoint is missing, but saved artifacts remain."
        case .unreadable: reason = "The checkpoint or its directory cannot be read safely."
        case .malformed: reason = "The checkpoint could not be decoded."
        case .identityMismatch: reason = "The saved job identity does not match its directory."
        }
        return reason + " Preserve this folder and restore its verified job.json, then Refresh. New jobs wait until identity reconciliation is possible."
    }
}
public struct JobInventory: Sendable {
    public let jobs: [JobRecord]
    public let failures: [CheckpointFailure]
}

public actor Coordinator {
    @TaskLocal static var deliveryOverride: (any CoordinatorDelivery)?
    public let root: URL
    public init(root: URL = Persistence.defaultRoot) throws {
        let path = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard !path.contains("/CloudStorage/"), !path.contains("/Mobile Documents/") else {
            throw JoeyError.invalid("Working data must be outside synchronized Drive/iCloud storage")
        }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        self.root = try StorageManager.canonicalRoot(root)
    }
    /// Existing callers retain the readable-job array. UI and admission use
    /// the full inventory so a damaged checkpoint cannot silently disappear.
    public func jobs() throws -> [JobRecord] {try inventory().jobs}
    public func inventory() throws -> JobInventory {
        let directory = root.appendingPathComponent("jobs")
        guard FileManager.default.fileExists(atPath:directory.path) else {return JobInventory(jobs:[],failures:[])}
        let properties: Set<URLResourceKey> = [.isDirectoryKey,.isSymbolicLinkKey,.isRegularFileKey]
        let parent = try directory.resourceValues(forKeys:properties)
        guard parent.isDirectory == true,parent.isSymbolicLink != true else {
            throw JoeyError.dependency("The jobs directory cannot be read safely. Restore the existing local jobs directory before processing.")
        }
        var readable: [JobRecord] = []
        var failures: [CheckpointFailure] = []
        let entries = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:Array(properties),options:.skipsHiddenFiles)
        for entry in entries.sorted(by:{$0.lastPathComponent < $1.lastPathComponent}) {
            let id = entry.lastPathComponent
            do {
                let values = try entry.resourceValues(forKeys:properties)
                if values.isSymbolicLink == true {
                    failures.append(CheckpointFailure(directoryID:id,kind:.unreadable));continue
                }
                guard values.isDirectory == true else {continue}
                let checkpoint = entry.appendingPathComponent("job.json")
                if !FileManager.default.fileExists(atPath:checkpoint.path) {
                    if !(try FileManager.default.contentsOfDirectory(at:entry,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)).isEmpty {
                        failures.append(CheckpointFailure(directoryID:id,kind:.missing))
                    }
                    continue
                }
                let file = try checkpoint.resourceValues(forKeys:properties)
                guard file.isRegularFile == true,file.isSymbolicLink != true else {
                    failures.append(CheckpointFailure(directoryID:id,kind:.unreadable));continue
                }
                let job: JobRecord = try Persistence.load(checkpoint)
                guard job.id == id else {
                    failures.append(CheckpointFailure(directoryID:id,kind:.identityMismatch));continue
                }
                readable.append(job)
            } catch is DecodingError {
                failures.append(CheckpointFailure(directoryID:id,kind:.malformed))
            } catch {
                failures.append(CheckpointFailure(directoryID:id,kind:.unreadable))
            }
        }
        readable.sort {$0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt}
        return JobInventory(jobs:readable,failures:failures)
    }
    public func directory(for id: String) -> URL {root.appendingPathComponent("jobs").appendingPathComponent(id)}
    static func materializeReusableSource(_ source: SourceRecord, directory: URL, expectedSHA256: String?,
                                         archiveFallback: String?, copyExisting: Bool = false,
                                         download: (String,URL) async throws -> URL) async throws -> URL {
        guard expectedSHA256 == nil || expectedSHA256 == source.sha256 else {
            throw JoeyError.failed("Existing source identity differs from the requested archive hash")
        }
        try StorageManager.noLinks(directory)
        let archiveName = source.archiveReceipt?.name ?? ""
        let sourceExtension = URL(fileURLWithPath:source.path).pathExtension
        let suffix = sourceExtension.isEmpty ? (archiveName as NSString).pathExtension : sourceExtension
        let target = directory.appendingPathComponent(suffix.isEmpty ? "original" : "original."+suffix)
        func validate(_ file: URL) throws {
            var st = stat()
            guard lstat(file.path,&st) == 0,(st.st_mode & S_IFMT) == S_IFREG,st.st_nlink == 1,
                  st.st_size == source.bytes,try Integrity.sha256(file) == source.sha256 else {
                throw JoeyError.failed("Reusable source bytes differ from the saved source identity")
            }
        }
        var targetStat = stat()
        if lstat(target.path,&targetStat) == 0 {try validate(target);return target}
        if errno != ENOENT {throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno))}

        let prior = URL(fileURLWithPath:source.path)
        var sourceStat = stat()
        if lstat(prior.path,&sourceStat) == 0 {
            guard (sourceStat.st_mode & S_IFMT) == S_IFREG,sourceStat.st_size == source.bytes,
                  try Integrity.sha256(prior) == source.sha256 else {
                throw JoeyError.failed("Original source changed; preserved job cannot silently switch inputs")
            }
            guard copyExisting else {return prior}
            try Persistence.checkDisk(at:directory,requiredBytes:source.bytes)
            let partial = directory.appendingPathComponent(".original-copy-"+UUID().uuidString)
            defer {try? FileManager.default.removeItem(at:partial)}
            try FileManager.default.copyItem(at:prior,to:partial)
            try validate(partial)
            try FileManager.default.moveItem(at:partial,to:target)
            return target
        }
        guard errno == ENOENT else {throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno))}

        let reference: String
        if Records.archiveReceiptMatchesSource(source),let saved = source.archiveReference,
           let receipt = source.archiveReceipt,Records.archiveID(saved) == receipt.id {
            reference = saved
        } else if let archiveFallback,expectedSHA256 == source.sha256,
                  let url = URL(string:archiveFallback),url.scheme == "https",url.host == "drive.google.com",
                  Records.archiveID(archiveFallback) != nil {
            reference = archiveFallback
        } else {
            throw JoeyError.dependency("Reusable source copy was evicted and no hash-bound Drive archive is available")
        }
        let restored = try await download(reference,directory)
        guard restored.standardizedFileURL.deletingLastPathComponent() == directory.standardizedFileURL else {
            throw JoeyError.invalid("Recovered source was not placed in the current job directory")
        }
        try StorageManager.noLinks(restored)
        try validate(restored)
        return restored
    }
    public func run(_ request: JobRequest, estimatedDuration: Double? = nil,
                    progress: @escaping @Sendable (JobRecord) async throws -> Void = {_ in}) async throws -> JobRecord {
        try await run(request,estimatedDuration:estimatedDuration,admitLink:nil,progress:progress)
    }
    /// Fresh link admission reconciles under the processing lock before the
    /// caller freezes ownership. Existing immutable callers use the overload above.
    public func run(_ request: JobRequest, estimatedDuration: Double? = nil,
                    admitLink: (@Sendable (JobRequest) async throws -> Void)?,
                    progress: @escaping @Sendable (JobRecord) async throws -> Void = {_ in}) async throws -> JobRecord {
        try await StorageManager.$processingRoot.withValue(root) {
            while true {
                let job = try await execute(request,estimatedDuration:estimatedDuration,admitLink:admitLink,progress:progress)
                guard let needed = job.storageRequiredBytes else {return job}
                // Hold the exclusive processing lock across capacity wait so a
                // second Joey process cannot adopt the same job. Cleanup uses
                // the held lock instead of opening a competing exclusive lock.
                let lock = try ProcessingLock(directory:root)
                do {
                    defer {withExtendedLifetime(lock) {}}
                    let storage = try StorageManager(root:root,lock:lock)
                    let checkpoint = directory(for:job.id).appendingPathComponent("job.json")
                    while true {
                        try Task.checkCancellation()
                        if try JobQueue.removedIDs(root:root).contains(job.id) {throw CancellationError()}
                        var current: JobRecord = try Persistence.load(checkpoint)
                        guard current.id == job.id, current.storageRequiredBytes != nil,
                              try Persistence.encoder.encode(current) == Persistence.encoder.encode(job) else {
                            // Another authorized writer advanced this checkpoint.
                            return current
                        }
                        try await Task.sleep(nanoseconds:StorageManager.capacityRetryNanoseconds)
                        if StorageManager.automaticCleanupEnabled(root:root) {
                            do {
                                let cleaned = try storage.clean()
                                if !cleaned.errors.isEmpty {
                                    current.storageWarnings = (current.storageWarnings ?? []) + cleaned.errors
                                    try Persistence.save(current,to:checkpoint)
                                }
                            } catch {
                                current.storageWarnings = (current.storageWarnings ?? []) + [error.localizedDescription]
                                try Persistence.save(current,to:checkpoint)
                            }
                        }
                        if try StorageManager.capacity(at:root).free >= needed {break}
                    }
                } catch {
                    // Lock ownership is already exclusive here. Never overwrite a
                    // checkpoint another writer advanced while we waited.
                    let checkpoint = directory(for:job.id).appendingPathComponent("job.json")
                    if let current: JobRecord = try? Persistence.load(checkpoint),
                       current.storageRequiredBytes != nil,
                       (try? Persistence.encoder.encode(current)) == (try? Persistence.encoder.encode(job)) {
                        var paused = current
                        paused.state = .cancelled;paused.storageRequiredBytes = nil
                        paused.stage = "Paused while storage blocked"
                        paused.error = "Paused while storage blocked; progress preserved"
                        paused.updatedAt = Date()
                        try? Persistence.save(paused,to:checkpoint)
                        try? await progress(paused)
                    }
                    throw error
                }
            }
        }
    }
    /// Move unreadable checkpoints out of `jobs/` so new intake can resume.
    /// Bytes are preserved under `preserved-corrupt-checkpoints/` for recovery.
    @discardableResult
    public func isolateCheckpointFailures() throws -> [String] {
        let lock = try ProcessingLock(directory:root)
        defer {withExtendedLifetime(lock) {}}
        let failures = try inventory().failures
        guard !failures.isEmpty else {return []}
        let stamp = ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-")
        let quarantine = root.appendingPathComponent("preserved-corrupt-checkpoints/"+stamp,isDirectory:true)
        try FileManager.default.createDirectory(at:quarantine,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var moved: [String] = []
        for failure in failures {
            let source = directory(for:failure.directoryID)
            let destination = quarantine.appendingPathComponent(failure.directoryID,isDirectory:true)
            guard FileManager.default.fileExists(atPath:source.path) else {continue}
            try FileManager.default.moveItem(at:source,to:destination)
            moved.append(failure.directoryID)
        }
        return moved
    }
    private func execute(_ request: JobRequest, estimatedDuration: Double?,
                         admitLink: (@Sendable (JobRequest) async throws -> Void)?,
                         progress: @escaping @Sendable (JobRecord) async throws -> Void) async throws -> JobRecord {
        let supplied = try Persistence.decoder.decode(JobRequest.self,from:Persistence.encoder.encode(request))
        try supplied.validate(requireCurrentCapability:false)
        let lock = try ProcessingLock(directory:root)
        defer {withExtendedLifetime(lock) {}}
        // New IDs omit renewable observations. Older IDs remain authoritative:
        // locate their immutable contract and retain their directory/receipts.
        let identity = try supplied.identityData()
        let inventory = try inventory()
        let checkpoints = inventory.jobs
        var matches = try checkpoints.filter {try $0.request.identityData() == identity}
        if matches.isEmpty, admitLink != nil,
           let prior = try ProductionIntake.existingRequest(matching:supplied,requests:checkpoints.map(\.request)) {
            let priorIdentity = try prior.identityData()
            matches = try checkpoints.filter {try $0.request.identityData() == priorIdentity}
        }
        guard matches.count <= 1 else {throw JoeyError.invalid("Multiple checkpoints match this job; reconcile existing identities before resume")}
        if matches.isEmpty,try checkpoints.contains(where:{try $0.request.identityData(ignoringProfile:true) == supplied.identityData(ignoringProfile:true)}) {
            throw JoeyError.invalid("Resume changes the saved account, upload surface or technical constraints; existing job preserved")
        }
        guard !matches.isEmpty || inventory.failures.isEmpty else {
            throw JoeyError.dependency("Unreadable checkpoint identities prevent creating a new job. Restore the reported job.json files and Refresh history. Existing jobs and accepted files are preserved.")
        }
        let id = try matches.first?.id ?? supplied.stableID()
        let dir = directory(for:id), checkpoint = dir.appendingPathComponent("job.json")
        if matches.isEmpty,FileManager.default.fileExists(atPath:checkpoint.path) {
            throw JoeyError.invalid("Existing checkpoint at stable job identity cannot be reconciled; preserve it for recovery")
        }
        let existing = matches.first
        let job = existing ?? JobRecord(id:id,request:supplied)
        let mediaPath = try StorageManager.mediaDirectoryPath(root:root,jobID:id)
        return try await StorageManager.$jobMediaDirectory.withValue(mediaPath.path == dir.path ? nil : mediaPath) {
            try await process(job, isNew:existing == nil, supplied:supplied, estimatedDuration:estimatedDuration,
                              checkpoint:checkpoint, mediaPath:mediaPath, lock:lock, admitLink:admitLink, progress:progress)
        }
    }

    private func process(_ savedJob: JobRecord, isNew: Bool, supplied: JobRequest, estimatedDuration: Double?,
                         checkpoint: URL, mediaPath: URL, lock: ProcessingLock,
                         admitLink: (@Sendable (JobRequest) async throws -> Void)?,
                         progress: @escaping @Sendable (JobRecord) async throws -> Void) async throws -> JobRecord {
        var job = savedJob
        let id = job.id, dir = checkpoint.deletingLastPathComponent()
        func existingMedia(_ filename: String) throws -> URL {
            try StorageManager.existingMediaURL(filename:filename,mediaDirectory:mediaPath,checkpointDirectory:dir)
        }
        guard try !JobQueue.removedIDs(root:root).contains(id) else {
            throw JoeyError.dependency("This job was removed from the queue. Restore it from Removed Jobs before resuming; saved files and delivery records are retained.")
        }
        var request = job.request
        // Save email ownership before creating or mutating the job checkpoint.
        // Holding the processing lock across admission closes the discovery race
        // without leaving a resumable checkpoint orphaned from its mail ledger.
        try await admitLink?(request)
        let config = try Configuration.load(root:root,discoverTranscription:job.state != .completed && job.completionReconciliationRequired != true && request.transcriptPolicy != .modelIndependent)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        // Persist a crash-safe scaffold immediately after email freeze / admission
        // so a request/jobID mapping cannot exist without a recoverable checkpoint.
        if isNew, !FileManager.default.fileExists(atPath:checkpoint.path) {
            job.state = .processing
            job.stage = "admitted"
            job.updatedAt = Date()
            try Persistence.save(job,to:checkpoint)
        }
        func save() async throws {
            job.updatedAt = Date(); try Persistence.save(job,to:checkpoint); try await progress(job)
        }
        func renewCapabilityEvidence(requireCurrent: Bool) throws {
            request.profile = try request.profile.renewingEvidence(from:supplied.profile,requireCurrentEvidence:false)
            request = try config.renewingCapabilities(in:request,requireCurrentEvidence:requireCurrent)
            job.request = request
        }
        func authorizeNewOperation() throws {
            try Task.checkCancellation()
            if try JobQueue.removedIDs(root:root).contains(id) {throw CancellationError()}
            try request.profile.validate()
        }
        var completedReadbackPassed = false
        // A Taxstone completed checkpoint with missing owner-specific register
        // evidence re-enters delivery reconciliation. Other invalid completed
        // checkpoints retain the existing guard and never present green.
        let reopenAttempt = job.state == .completed || job.completionReconciliationRequired == true
        let taxstoneNeedsReconciliation = request.owner == .taxstone && reopenAttempt &&
            ((job.hasRequiredPackageEvidence && !job.hasRequiredCompletionEvidence) ||
             (job.completionReconciliationRequired == true && job.hasRequiredPackageEvidenceBeforeFinalCompanions))
        let reopeningCompleted = reopenAttempt && !taxstoneNeedsReconciliation
        var sourceValidationSnapshot = job
        var validatingSource = false
        var validatingAcceptedPlan = false
        do {
            if taxstoneNeedsReconciliation {
                try renewCapabilityEvidence(requireCurrent:true)
                let packageReady = job.hasRequiredPackageEvidence
                guard packageReady || job.hasRequiredPackageEvidenceBeforeFinalCompanions else {
                    throw JoeyError.failed("Completed Taxstone checkpoint lacks package evidence; register reconciliation skipped")
                }
                if job.completionManifestValidated == true {
                    try job.validateAcceptedPlan()
                } else if packageReady {
                    try Records.validateSavedManifest(job:job,directory:dir)
                } else {
                    try job.validateAcceptedPlan()
                }
                // Reconciliation helpers can require a guarded temporary download even
                // when this completed legacy job has never had an external media folder.
                _ = try StorageManager.mediaDirectory(root:root,jobID:id)
                job.completionManifestValidated = true
                let delivery: any CoordinatorDelivery = try Self.deliveryOverride ?? DriveDelivery(remote:config.rcloneRemote)
                // Persist the recovery route before any externally visible
                // transition. A termination after this checkpoint must resume
                // register-only reconciliation, not normal processing.
                job.completionReconciliationRequired = true
                job.state = .filed; job.stage = "register reconciliation"; job.error = nil; try await save()
                if let source = job.source, !Records.archiveReceiptMatchesSource(source) {
                    guard Records.archiveID(source.archiveReference) != nil else {
                        throw JoeyError.failed("Existing Taxstone archive identity is missing; source readback cannot be verified")
                    }
                    try authorizeNewOperation()
                    let archive = try await delivery.archive(source:source,request:request)
                    guard archive.id == Records.archiveID(source.archiveReference) else {
                        throw JoeyError.failed("Existing Taxstone archive readback resolved to a different Drive file")
                    }
                    job.source?.archiveReceipt = archive
                    job.source?.archiveReference = archive.url
                    try await save()
                }
                try authorizeNewOperation()
                if job.verifiedTaxstoneRegisterRowCount != job.clips.count {
                    job.taxstoneRegisterEvidence = try await delivery.reconcileTaxstoneRegister(job:job)
                    try await save()
                }
                var final = job; final.state = .filed; final.stage = "Final companion readback; completion authority is the durable app checkpoint"; final.error = nil
                let finalFiles = try Records.write(job:final,directory:dir)
                for file in finalFiles where ["clip_manifest.json","RECONCILE.md"].contains(file.lastPathComponent) {
                    try authorizeNewOperation()
                    job.companions[file.lastPathComponent] = try await delivery.upload(file,name:nil,parent:job.folderID!,destination:try DestinationResolver.resolve(source:job.source!,request:job.request,asset:.clip),replaceCompanion:true)
                    try await save()
                }
                job.stage = "final Drive package verification"; try await save()
                guard job.hasRequiredCompletionEvidence else {throw JoeyError.failed("Required Taxstone register evidence is missing or incorrectly routed")}
                try await delivery.verifyPackage(job:job,directory:dir)
                job.state = .completed; job.stage = "complete"; job.error = nil
                job.completionReconciliationRequired = nil
                job.completionManifestValidated = nil
                job.updatedAt = Date(); try Persistence.save(job,to:checkpoint)
                completedReadbackPassed = true
                try await progress(job)
                return job
            }
            if reopeningCompleted {
                guard job.hasRequiredCompletionEvidence else {throw JoeyError.failed("Completed checkpoint lacks required delivery evidence")}
                try Records.validateSavedManifest(job:job,directory:dir)
                for clip in job.clips {
                    let local = try existingMedia(clip.filename)
                    if FileManager.default.fileExists(atPath:local.path) {
                        guard try Integrity.sha256(local) == clip.sha256 else {throw JoeyError.failed("Completed output changed: \(clip.filename)")}
                    }
                }
                // Available local bytes match accepted receipts. Missing caches
                // do not prove a remote copy is absent. Reopening does not claim
                // a new provider readback or require network access.
                completedReadbackPassed = true
                let previous = job.request
                try renewCapabilityEvidence(requireCurrent:false)
                let reconciled = job.completionReconciliationRequired == true
                job.completionReconciliationRequired = nil
                job.state = .completed;job.stage = "complete";job.error = nil
                if job.request != previous || reconciled {try await save()}
                if job.postDeliveryMediaCleanup != nil {
                    do {
                        let storage = try StorageManager(root:root,lock:lock)
                        try storage.resumePostDeliveryMediaCleanup(job:&job,checkpoint:checkpoint)
                    } catch {
                        job.storageWarnings = (job.storageWarnings ?? []) + ["Post-delivery media cleanup remains resumable: "+error.localizedDescription]
                        try? Persistence.save(job,to:checkpoint)
                    }
                }
                try await progress(job); return job
            }
            job.stage = "capability verification"
            try renewCapabilityEvidence(requireCurrent:true)
            sourceValidationSnapshot = job
            let delivery: any CoordinatorDelivery = try Self.deliveryOverride ?? DriveDelivery(remote:config.rcloneRemote)
            job.error = nil; job.storageRequiredBytes = nil;job.state = .processing; job.stage = "source"; try await save()
            try authorizeNewOperation()
            let mediaDir = try StorageManager.mediaDirectory(root:root,jobID:id)
            let storage = try StorageManager(root:root,lock:lock)
            if StorageManager.automaticCleanupEnabled(root:root) {
                do {
                    let cleaned = try storage.clean()
                    if !cleaned.errors.isEmpty {
                        job.storageWarnings = (job.storageWarnings ?? []) + cleaned.errors
                    }
                } catch {
                    job.storageWarnings = (job.storageWarnings ?? []) + [error.localizedDescription]
                }
            }
            if job.source == nil, let duration = estimatedDuration ?? request.expectedDuration {
                guard duration.isFinite,duration > 0,duration < 1_000_000 else {throw JoeyError.invalid("Invalid episode duration for storage admission")}
            }
            // Acquisition adapters admit their own writes after choosing the
            // actual source. Local/reusable originals need no second download.
            // Admit all remaining outputs and render scratch after inspection,
            // when free capacity already accounts for the retained original.
            if job.clips.isEmpty || job.clips.contains(where:{$0.qa?.passed != true}) {
                try Persistence.checkDisk(at:root,requiredBytes:128*1024*1024)
            }
            if request.productionWorkflow == .joeBudden, job.source == nil {
                let metadata = try await SourceDiscovery.lookup(request.originalURL!)
                guard metadata.channelID == SourceDiscovery.joeChannelID, metadata.episodeNumber != nil else {
                    throw JoeyError.invalid("Joe Budden requires a numbered full episode from Joe Budden TV on YouTube")
                }
            }
            validatingSource = true
            let reusable = try jobs().first {candidate in
                candidate.source?.id == request.sourceID && candidate.source?.owner == request.owner &&
                candidate.source?.originalURL == request.originalURL && candidate.source != nil
            }
            let sourceURL: URL
            var reusableTranscript: Transcript?
            if let prior = job.source {
                if FileManager.default.fileExists(atPath:prior.path) {
                    sourceURL = URL(fileURLWithPath:prior.path)
                } else {
                    sourceURL = try await Self.materializeReusableSource(prior,directory:mediaDir,
                        expectedSHA256:request.expectedSourceSHA256 ?? prior.sha256,
                        archiveFallback:request.archiveReference ?? prior.archiveReference) {reference,directory in
                            try await delivery.downloadOriginal(reference:reference,directory:directory)
                        }
                    var restored = prior;restored.path = sourceURL.path;job.source = restored
                }
            }
            else if request.localPath == nil, let prior = reusable?.source {
                sourceURL = try await Self.materializeReusableSource(prior,directory:mediaDir,
                    expectedSHA256:request.expectedSourceSHA256,archiveFallback:request.archiveReference,
                    copyExisting:mediaDir.path != dir.path || reusable?.request.localPath != nil) {reference,directory in
                        try await delivery.downloadOriginal(reference:reference,directory:directory)
                    }
                var copy = prior; copy.title = request.title; copy.episodeDate = request.episodeDate
                copy.path = sourceURL.path;copy.authorizationBasis = request.authorizationBasis; job.source = copy
                reusableTranscript = reusable?.transcript
            } else if request.localPath == nil, let archive = request.archiveReference {
                sourceURL = try await delivery.downloadOriginal(reference:archive,directory:mediaDir)
            } else if request.localPath == nil, dir.path != mediaDir.path,
                      let legacy = try await Acquisition.completedOriginal(request,directory:dir) {
                sourceURL = legacy
            } else {
                sourceURL = try await Acquisition.acquire(request,directory:mediaDir)
            }
            if let source = job.source {
                guard source.path == sourceURL.path, try Integrity.sha256(sourceURL) == source.sha256 else {throw JoeyError.failed("Original source changed; preserved job cannot silently switch inputs")}
            } else {
                job.source = try await Media.inspect(sourceURL,request:request)
            }
            guard var source = job.source else {throw JoeyError.failed("Missing inspected source")}
            try Media.validateSourceDuration(source.duration,expected:request.expectedDuration)
            if let expected = request.expectedSourceSHA256, source.sha256 != expected {
                throw JoeyError.failed("Archived original differs from inventory source SHA-256")
            }
            let checked = try await Media.revalidatingClassification(source,request:request)
            if checked.kind != source.kind,
               job.clips.contains(where:{$0.qa?.passed == true || $0.drive != nil}) || job.folderID != nil ||
                !job.companions.isEmpty || !job.registerRows.isEmpty {
                throw JoeyError.failed("Source classification conflicts with accepted audio presentation or delivery evidence; original metadata, clips, QA, receipts and companion files preserved. This job cannot resume filing.")
            }
            source = checked;job.source = source
            try await save()
            validatingSource = false
            if !job.clips.isEmpty, job.clips.allSatisfy({$0.qa?.passed == true}) {
                job.stage = "accepted plan verification"
                validatingAcceptedPlan = true
                try job.validateAcceptedPlan()
                validatingAcceptedPlan = false
            }
            if let transcript = reusableTranscript {
                try transcript.validate(sourceID:source.id,sha256:source.sha256,duration:source.duration)
                try Persistence.save(transcript,to:mediaDir.appendingPathComponent("transcript.json"))
            }
            // Accepted recovery follows each hash-bound saved canvas, not the
            // recipe for a new render. Receipts predating framing evidence use
            // the actual verified file dimensions. Validate before any provider
            // operation and preserve accepted evidence if recovery fails.
            job.stage = "accepted export verification"
            validatingAcceptedPlan = true
            var remaining = job.clips.isEmpty ? source.duration : 0
            for clip in job.clips {
                let output = try existingMedia(clip.filename)
                guard clip.qa?.passed == true,clip.qa?.outputSHA256 == clip.sha256,
                      let hash = clip.sha256,(try? Integrity.sha256(output)) == hash else {
                    remaining += clip.expectedDuration;continue
                }
                if let canvas = clip.qa?.acceptedCanvas {
                    _ = try request.profile.acceptedOutputProfile(width:canvas.width,height:canvas.height)
                } else {
                    let measured = try await Media.probe(output)
                    guard let width = measured.video?.width,let height = measured.video?.height,
                          try Integrity.sha256(output) == hash else {
                        throw JoeyError.failed("Accepted output dimensions cannot be verified; existing media preserved")
                    }
                    _ = try request.profile.acceptedOutputProfile(width:width,height:height)
                }
            }
            if remaining > 0 {_ = try request.profile.outputProfile(for:source.kind)}
            validatingAcceptedPlan = false
            if remaining > 0 {
                try Persistence.checkDisk(at:root,requiredBytes:StorageManager.peakBytes(duration:remaining,sourceBytes:0,clipDuration:min(remaining,request.profile.maxDuration),audio:source.kind == .audio))
            }
            if request.productionWorkflow != nil {
                job.stage = "original archive verification";try await save()
                try authorizeNewOperation()
                let archive = try await delivery.archive(source:source,request:request)
                source.archiveReference = archive.url;source.archiveReceipt = archive
                job.source = source;try await save()
            }
            if request.productionWorkflow == .taxstoneLibrary,
               !FileManager.default.fileExists(atPath:mediaDir.appendingPathComponent("transcript.json").path),
               !FileManager.default.fileExists(atPath:dir.appendingPathComponent("transcript.json").path),
               let entry = try TaxstoneEvidence.load().first(where:{"soundcloud:"+$0.trackID == source.id}),
               entry.transcript != nil {
                _ = try TaxstoneEvidence.convertTranscript(entry,source:source,to:mediaDir.appendingPathComponent("transcript.json"))
            }
            // Persisted deterministic plans never silently acquire editorial
            // approval merely because a transcript later appears on disk.
            if job.planningBasis != .deterministicTime {
                job.stage = "transcription"; try await save()
                try Task.checkCancellation()
                job.transcript = try await Acquisition.transcript(source:source,request:request,configuration:config,directory:mediaDir,legacyDirectory:dir)
                try await save()
            }
            if job.clips.isEmpty {
                job.stage = "planning"
                try authorizeNewOperation()
                if let transcript = job.transcript {
                    job.exclusions = Editorial.exclusions(request,transcript:transcript)
                    if request.productionWorkflow == .taxstoneLibrary,request.taxstoneReuse?.isEmpty == false {
                        job.clips = try await TaxstoneReuse.plan(request:request,source:source,transcript:transcript,exclusions:job.exclusions,provider:delivery,directory:mediaDir,evidenceDirectory:dir)
                    } else {job.clips = try Editorial.plan(request:request,source:source,transcript:transcript,exclusions:job.exclusions)}
                    job.planningBasis = .transcriptAssisted
                } else {
                    job.exclusions = []
                    job.clips = try Editorial.planWithoutTranscript(request:request,source:source)
                    job.planningBasis = .deterministicTime
                }
                try await save()
            }
            var branding: JoeBranding?
            var artwork = request.artwork
            var artworkValidated = false
            var failures: [String] = []
            for index in job.clips.indices {
                try Task.checkCancellation()
                let clip = job.clips[index]
                let existing = try existingMedia(clip.filename)
                if clip.qa?.passed == true, let sha = clip.sha256, (try? Integrity.sha256(existing)) == sha {continue}
                let output = mediaDir.appendingPathComponent(clip.filename)
                // Keep any prior acceptance binding until the clip is replaced and
                // the full plan is rebound after all accepted clips pass.
                if source.kind == .audio, !artworkValidated {
                    job.stage = "artwork"; try await save()
                    try authorizeNewOperation()
                    let receipt = dir.appendingPathComponent("artwork.json")
                    if artwork == nil, FileManager.default.fileExists(atPath:receipt.path) {
                        do {artwork = try Persistence.load(receipt)}
                        catch {throw JoeyError.dependency("Saved artwork receipt cannot be read. Restore its verified evidence in the existing job folder before rendering. Accepted clips are retained.")}
                    }
                    var resolvedArtwork = false
                    if artwork == nil {
                        guard request.transcriptPolicy != .modelIndependent else {throw JoeyError.dependency("Model-independent local audio requires supplied approved artwork")}
                        artwork = try await delivery.resolveArtwork(source:source,configuration:config,root:dir)
                        resolvedArtwork = true
                    }
                    guard let art = artwork, art.owner == source.owner,
                          source.owner == .dub ? (art.sourceID == nil || art.sourceID == source.id) : art.sourceID == source.id else {
                        throw JoeyError.invalid("Saved artwork does not match this creator and episode. Restore the approved artwork evidence before rendering. Accepted clips are retained.")
                    }
                    try art.file.validate()
                    if resolvedArtwork {try Persistence.save(art,to:receipt)}
                    artworkValidated = true
                }
                // Attempt directories fence writers left by abrupt termination;
                // the native supervisor also terminates orphan process groups.
                try Persistence.checkDisk(at:root,requiredBytes:StorageManager.peakBytes(duration:clip.expectedDuration,sourceBytes:0,clipDuration:clip.expectedDuration, audio:source.kind == .audio))
                let work = try storage.begin(jobID:job.id,clipID:clip.id)
                let partial = work.appendingPathComponent("render.partial.mp4")
                do {
                    job.stage = "render clip \(clip.id)"; try await save()
                    try authorizeNewOperation()
                    if request.productionWorkflow == .joeBudden,branding == nil {branding = try JoeBranding.load(root:root)}
                    let render: RenderReceipt
                    var prevalidatedQA: QAReport?
                    let priorCandidates = try storage.priorAttemptDirectories(jobID:job.id,clipID:clip.id,excluding:work)
                    let reusableCandidate = priorCandidates.first { candidate in
                        (try? StorageManager.noLinks(candidate.appendingPathComponent("render.partial.mp4"))) != nil &&
                        (try? StorageManager.noLinks(candidate.appendingPathComponent("render.json"))) != nil
                    }
                    let candidateDirs = [work] + [reusableCandidate].compactMap { $0 }
                    var reused: (RenderReceipt, QAReport)?
                    for candidate in candidateDirs {
                        let candidatePartial = candidate.appendingPathComponent("render.partial.mp4")
                        let candidateReceiptURL = candidate.appendingPathComponent("render.json")
                        guard FileManager.default.fileExists(atPath:candidatePartial.path),
                              FileManager.default.fileExists(atPath:candidateReceiptURL.path),
                              let existing: RenderReceipt = try? Persistence.load(candidateReceiptURL) else {
                            continue
                        }
                        let validated: QAReport
                        do {
                            validated = try await Media.validate(output:candidatePartial,source:source,clip:clip,profile:request.profile,render:existing,work:work)
                        } catch {
                            if error is CancellationError || error is StorageBlocked {throw error}
                            if clip.failureStage == "QA clip \(clip.id)",
                               let priorError = clip.error,
                               priorError == error.localizedDescription,
                               (existing.joeBranding != nil) == (branding != nil) {
                                job.stage = "QA clip \(clip.id)"; try await save()
                                throw error
                            }
                            continue
                        }
                        if candidate.standardizedFileURL != work.standardizedFileURL {
                            if FileManager.default.fileExists(atPath:partial.path) {try FileManager.default.removeItem(at:partial)}
                            try FileManager.default.copyItem(at:candidatePartial,to:partial)
                            try Persistence.save(existing,to:work.appendingPathComponent("render.json"))
                        }
                        reused = (existing,validated)
                        break
                    }
                    if let (existing,validated) = reused {
                        render = existing
                        prevalidatedQA = validated
                    } else {render = try await Media.render(source:source,clip:clip,profile:request.profile,artwork:artwork,work:work,output:partial,branding:branding)}
                    job.stage = "QA clip \(clip.id)"; try await save()
                    var qa: QAReport
                    if let prevalidatedQA {
                        qa = prevalidatedQA
                    } else {
                        do {qa = try await Media.validate(output:partial,source:source,clip:clip,profile:request.profile,render:render,work:work)}
                        catch {
                            if error is CancellationError || error is StorageBlocked {throw error}
                            if clip.failureStage == "QA clip \(clip.id)", clip.error == error.localizedDescription {
                                throw error
                            }
                            // One supported clean re-encode repairs partial/corrupt
                            // local writes. Deterministic failure stays an error.
                            try authorizeNewOperation()
                            let repaired = try await Media.render(source:source,clip:clip,profile:request.profile,artwork:artwork,work:work,output:partial,branding:branding)
                            qa = try await Media.validate(output:partial,source:source,clip:clip,profile:request.profile,render:repaired,work:work)
                        }
                    }
                    if !job.unavailableTranscriptFeatures.isEmpty {
                        qa.limitations += job.unavailableTranscriptFeatures.map {"UNAVAILABLE: "+$0}
                    }
                    if existing.path != output.path {
                        // This legacy clip needs replacement. Keep its bytes on the original
                        // volume, then promote the newly verified file on the media volume.
                        let backup = existing.deletingLastPathComponent().appendingPathComponent("preserved-"+UUID().uuidString+"-"+clip.filename)
                        try FileManager.default.moveItem(at:existing,to:backup)
                    }
                    if FileManager.default.fileExists(atPath:output.path) {
                        if try Integrity.sha256(output) != qa.outputSHA256 {
                            let preserved = mediaDir.appendingPathComponent("preserved-"+UUID().uuidString+"-"+clip.filename)
                            try FileManager.default.moveItem(at:output,to:preserved)
                        } else {try FileManager.default.removeItem(at:partial)}
                    }
                    if FileManager.default.fileExists(atPath:partial.path) {try FileManager.default.moveItem(at:partial,to:output)}
                    let probe = try await Media.probe(output)
                    job.clips[index].qa = qa; job.clips[index].sha256 = qa.outputSHA256
                    job.clips[index].failureStage = nil; job.clips[index].error = nil
                    job.clips[index].measuredDuration = probe.duration
                    job.clips[index].bytes = ((try FileManager.default.attributesOfItem(atPath:output.path))[.size] as? NSNumber)?.int64Value
                    try await save()
                    let evidence = dir.appendingPathComponent("evidence/\(clip.id)")
                    var retainedReceipt = render
                    retainedReceipt.selectedAudio = nil; retainedReceipt.background = nil; retainedReceipt.waveformPCM = nil
                    try Persistence.save(retainedReceipt,to:evidence.appendingPathComponent("render.json"))
                    try Persistence.save(qa,to:evidence.appendingPathComponent("qa.json"))
                    // Only disposable data created for this accepted attempt is
                    // removed. Original, verified output and evidence remain.
                    do {try storage.closeAttempt(work,jobID:job.id)}
                    catch {
                        job.storageWarnings = (job.storageWarnings ?? []) + ["Scratch preserved: "+error.localizedDescription]
                        try await save()
                    }
                    if StorageManager.automaticCleanupEnabled(root:root) {
                        do {
                            let cleaned = try storage.clean()
                            if !cleaned.errors.isEmpty {
                                job.storageWarnings = (job.storageWarnings ?? []) + cleaned.errors
                                try await save()
                            }
                        } catch {
                            job.storageWarnings = (job.storageWarnings ?? []) + [error.localizedDescription]
                            try await save()
                        }
                    }
                } catch {
                    // Processes.run drains its supervisor before throwing. A
                    // sealed failed attempt remains protected until this clip
                    // has a durable accepted replacement and retained QA.
                    try? storage.closeAttempt(work,jobID:job.id)
                    if error is CancellationError || error is StorageBlocked {throw error}
                    failures.append("Clip \(clip.id): \(error.localizedDescription)")
                    job.clips[index].failureStage = job.stage; job.clips[index].error = error.localizedDescription
                    try await save()
                }
            }
            guard failures.isEmpty, job.clips.allSatisfy({$0.qa?.passed == true}) else {throw JoeyError.failed(failures.joined(separator:"\n"))}
            if request.mode == .fullShow {try Planning.validateCoverage(duration:source.duration,exclusions:job.exclusions.map(\.interval),clips:job.clips.map(\.intervals))}
            try job.validateAcceptedPlan()
            job.acceptedPlanSHA256 = try job.acceptancePlanHash()
            job.state = .qaPassed; job.stage = "local package"; try await save()
            _ = try Records.write(job:job,directory:dir)
            if !request.fileToDrive {return job}
            guard job.unavailableTranscriptFeatures.isEmpty else {
                throw JoeyError.dependency("Production requirements incomplete: "+job.unavailableTranscriptFeatures.joined(separator:"; ")+". Local media QA passed; no filing or register write attempted.")
            }
            if request.productionWorkflow == nil {
                job.stage = "original archive verification"; try await save()
                try authorizeNewOperation()
                let archive = try await delivery.archive(source:source,request:request)
                source.archiveReference = archive.url;source.archiveReceipt = archive
                job.source = source;try await save()
            }
            job.stage = "Drive folder"; try await save()
            try authorizeNewOperation()
            let destination = try DestinationResolver.resolve(source:source,request:request,asset:.clip)
            job.folderID = try await delivery.episodeFolder(source:source,request:request,jobID:job.id,existingFolderID:job.folderID,intentURL:dir.appendingPathComponent("folder-intent.json")); try await save()
            let folder = job.folderID!
            var filingErrors: [String] = []
            for index in job.clips.indices {
                do {
                    job.stage = "Drive clip \(job.clips[index].id)"; try await save()
                    try authorizeNewOperation()
                    let receipt = try await delivery.upload(try existingMedia(job.clips[index].filename),name:nil,parent:folder,destination:destination,replaceCompanion:false)
                    guard receipt.parent == folder, receipt.destination == destination else {throw JoeyError.failed("Clip receipt has the wrong episode parent or destination")}
                    try Self.acceptDelivery(receipt,for:&job.clips[index])
                    try await save()
                } catch {
                    if error is CancellationError || error is StorageBlocked {throw error}
                    filingErrors.append("Clip \(job.clips[index].id): \(error.localizedDescription)")
                    job.clips[index].failureStage = job.stage; job.clips[index].error = error.localizedDescription
                    try await save()
                }
            }
            guard filingErrors.isEmpty else {throw JoeyError.failed(filingErrors.joined(separator:"\n"))}
            job.state = .filed; job.stage = "companion records"; try await save()
            let files = try Records.write(job:job,directory:dir)
            for file in files where !["clip_manifest.json","RECONCILE.md"].contains(file.lastPathComponent) {
                try authorizeNewOperation()
                job.companions[file.lastPathComponent] = try await delivery.upload(file,name:nil,parent:folder,destination:destination,replaceCompanion:true); try await save()
            }
            job.stage = "register reconciliation"; try await save()
            try authorizeNewOperation()
            if request.owner == .taxstone {
                job.taxstoneRegisterEvidence = try await delivery.reconcileTaxstoneRegister(job:job)
            } else {
                job.registerRows = try await delivery.reconcileRegister(job:job,tab:config.registerTab)
            }
            try await save()
            // Stage final records with all clip/index/transcript/register proofs.
            // Completion is committed locally only after their own readback.
            var final = job; final.state = .filed; final.stage = "Final companion readback; completion authority is the durable app checkpoint"; final.error = nil
            let finalFiles = try Records.write(job:final,directory:dir)
            for file in finalFiles where ["clip_manifest.json","RECONCILE.md"].contains(file.lastPathComponent) {
                try authorizeNewOperation()
                job.companions[file.lastPathComponent] = try await delivery.upload(file,name:nil,parent:folder,destination:destination,replaceCompanion:true); try await save()
            }
            job.stage = "final Drive package verification"; try await save()
            guard job.hasRequiredCompletionEvidence else {throw JoeyError.failed("Required completion evidence is missing or incorrectly routed")}
            try await delivery.verifyPackage(job:job,directory:dir)
            job.state = .completed; job.stage = "complete"; job.error = nil
            do {
                job.postDeliveryMediaCleanup = try storage.preparePostDeliveryMediaCleanup(job:job,directory:dir)
            } catch {
                job.postDeliveryMediaCleanup = nil
                job.storageWarnings = (job.storageWarnings ?? []) + ["Local media retained: cleanup ownership could not be captured after verified delivery. "+error.localizedDescription]
            }
            job.updatedAt = Date();try Persistence.save(job,to:checkpoint)
            completedReadbackPassed = true
            try await progress(job)
            guard job.postDeliveryMediaCleanup != nil else {return job}
            do {
                try storage.resumePostDeliveryMediaCleanup(job:&job,checkpoint:checkpoint)
                if StorageManager.automaticCleanupEnabled(root:root) {_ = try? storage.clean()}
                try await progress(job)
            } catch {
                job.storageWarnings = (job.storageWarnings ?? []) + ["Post-delivery media cleanup remains resumable: "+error.localizedDescription]
                try await save()
            }
            return job
        } catch {
            // A rejected renewal must not downgrade a verified completed job or
            // replace its evidence. Only new operations require fresh authority.
            if completedReadbackPassed {throw error}
            if validatingSource {
                // Source rejection is not a filing outage. Never grandfather
                // old QA or overwrite companions to describe contradictory input.
                job = sourceValidationSnapshot
                job.state = error is CancellationError ? .cancelled : .failed
                job.stage = "source"
                job.error = error is CancellationError ? "Cancelled; source evidence preserved for resume" : error.localizedDescription
                if let blocked = error as? StorageBlocked {
                    job.state = .processing;job.stage = "Storage blocked — capacity recheck in 60 seconds"
                    job.storageRequiredBytes = blocked.required
                } else {job.storageRequiredBytes = nil}
                try await save()
                return job
            }
            let hasAccepted = !job.clips.isEmpty && job.clips.allSatisfy {$0.qa?.passed == true}
            if reopeningCompleted || taxstoneNeedsReconciliation {job.completionReconciliationRequired = true}
            job.state = error is CancellationError ? .cancelled : (hasAccepted ? .qaPassed : .failed)
            if let blocked = error as? StorageBlocked {
                job.state = .processing;job.stage = "Storage blocked — capacity recheck in 60 seconds"
                job.storageRequiredBytes = blocked.required
            } else {job.storageRequiredBytes = nil}
            job.error = error is CancellationError ? "Cancelled; progress preserved for resume" : error.localizedDescription
            try await save()
            // Register-only recovery may already have uploaded final companion
            // bytes. Rewriting those files after a later verification failure
            // would make their saved receipts stale and block the next retry.
            if job.source != nil, !reopeningCompleted, !taxstoneNeedsReconciliation, !validatingAcceptedPlan {
                _ = try? Records.write(job:job,directory:dir)
            }
            return job
        }
    }
    static func acceptDelivery(_ receipt: DriveReceipt, for clip: inout ClipRecord) throws {
        guard receipt.name == clip.filename,receipt.sha256 == clip.sha256,
              receipt.bytes == clip.bytes,clip.qa?.passed == true,
              clip.qa?.outputSHA256 == receipt.sha256 else {
            throw JoeyError.failed("Verified delivery does not match the accepted clip identity")
        }
        clip.drive = receipt
        if clip.failureStage == "Drive clip \(clip.id)" {
            if let error = clip.error {
                clip.resolvedFailures = (clip.resolvedFailures ?? []) + [ResolvedClipFailure(stage:clip.failureStage!,error:error,resolvedAt:receipt.verifiedAt)]
            }
            clip.failureStage = nil;clip.error = nil
        }
    }
}
