#if SWIFT_PACKAGE
import JoeyCore
#endif
import SwiftUI
import AppKit
import Combine

enum JobAcceptance: Equatable {case accepted, deferred, unavailable}

@MainActor final class JobModel: ObservableObject {
    @Published var jobs: [JobRecord] = []
    @Published private(set) var removedJobIDs: Set<String> = []
    @Published private(set) var removingJobs = false
    @Published private(set) var activeJobID: String?
    var visibleJobs: [JobRecord] {jobs.filter {!removedJobIDs.contains($0.id)}}
    var removedJobs: [JobRecord] {jobs.filter {removedJobIDs.contains($0.id)}}
    @Published private(set) var checkpointFailures: [CheckpointFailure] = []
    @Published var selected: String?
    @Published var busy = false
    @Published private(set) var cancelling = false
    private var libraryPauseInProgress = false
    @Published var error: String?
    @Published var configuration: Configuration?
    @Published var deliveryCheck: String?
    @Published var checkingDelivery = false
    @Published var preparingSource = false
    @Published var scanningJoe = false
    @Published var latestJoe: DiscoveredSource?
    @Published var joeStatus = "Checking recent numbered episodes…"
    @Published var joeAutomation = JoeAutomationState()
    @Published var taxstoneLibrary = TaxstoneLibraryState()
    @Published var libraryBusy = false
    @Published var storage: StorageSnapshot?
    @Published var storageMessage: String?
    @Published var checkingStorage = false
    private var library: TaxstoneLibrary?
    var libraryTask: Task<Void,Never>?
    var automationRunning = false
    var automationTask: Task<Void,Never>?
    private var joeResumeRequested = false
    private var monitorTask: Task<Void,Never>?
    private var automationStateReadable = true
    private var recovering = true
    private var coordinator: Coordinator?
    private(set) var startupTask: Task<Void,Never>?
    private let recentJoeEpisodes: () async throws -> [DiscoveredSource]
    private let networkDeniedPreview: Bool
    /// Monotonic owner token so a finished run's late progress cannot revive
    /// busy state, overwrite a newer checkpoint, or start a duplicate worker.
    private var processingGeneration = 0
    var task: Task<Void,Never>?
    let root: URL
    let email: EmailIntakeModel
    init(root: URL = Persistence.defaultRoot, startsAutomatically: Bool = true,
         networkDeniedPreview: Bool = ProcessInfo.processInfo.environment["JOEY_NETWORK_DENIED_PREVIEW"] == "1",
         recentJoeEpisodes: @escaping () async throws -> [DiscoveredSource] = {try await SourceDiscovery.recentJoeEpisodes()}) {
        self.root = root
        self.networkDeniedPreview = networkDeniedPreview
        self.recentJoeEpisodes = recentJoeEpisodes
        self.email = EmailIntakeModel(root:root)
        do {coordinator = try Coordinator(root:root); configuration = try Configuration.load(root:root)}
        catch {self.error = error.localizedDescription}
        guard startsAutomatically else {return}
        startupTask = Task {
            await refresh()
            do {try email.store?.reconcile(jobs);email.publish()} catch {email.failedPersistence(error)}
            // Recover interrupted valid jobs once at launch. Explicitly
            // cancelled jobs remain cancelled until the user resumes them.
            let stateURL = root.appendingPathComponent("joe-automation.json")
            if FileManager.default.fileExists(atPath:stateURL.path) {
                do {joeAutomation = try Persistence.load(stateURL); joeStatus = joeAutomation.lastCheckError ?? joeStatus}
                catch {automationStateReadable = false;joeAutomation.lastError = "Saved automation state could not be read; preserve joe-automation.json and repair it before enabling automatic processing."}
            }
            do {library = try TaxstoneLibrary(root:root); taxstoneLibrary = await library!.snapshot()}
            catch {self.error = "Taxstone library state unreadable: "+error.localizedDescription}
            let queuedIDs = Set(joeAutomation.queue.map(\.id)).union(taxstoneLibrary.episodes.map(\.id))
            let emailJobs = Set(email.state.work.compactMap(\.jobID))
            // An unavailable ledger is unknown ownership, not an empty queue.
            // Explicit manual recovery and independently owned automation remain
            // available; unclassified startup recovery waits for a readable ledger.
            let pending = email.available ? visibleJobs.filter { $0.resumesAutomatically && !queuedIDs.contains($0.request.sourceID) && !emailJobs.contains($0.id) } : []
            for job in pending {
                start(job.request)
                await task?.value
            }
            recovering = false
            email.attach(to:self)
            if joeAutomation.enabled && !joeAutomation.queue.isEmpty {await runJoeQueue()}
            if taxstoneLibrary.enabled {startTaxstoneLibrary()}
            scanJoe()
            resumeJoeQueue()
            monitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {try await Task.sleep(nanoseconds:1_800_000_000_000)} catch {return}
                    guard let self else {return}
                    if self.joeAutomation.enabled {self.scanJoe()}
                }
            }
        }
    }
    func startLink(_ raw: String, content: LinkContent, mode: JobMode, archive: String, archiveRoot: String, transcript: String,
                   lookup: @escaping (String) async throws -> DiscoveredSource = {try await SourceDiscovery.lookup($0)}) {
        guard checkpointFailures.isEmpty else {
            error = "Restore the reported unreadable checkpoints and Refresh history before importing a new job. Existing readable jobs remain available."
            return
        }
        guard !cancelling, !busy, !libraryBusy, !preparingSource else {return}
        preparingSource = true;error = nil
        Task {
            defer {preparingSource = false}
            do {
                let raw = raw.trimmingCharacters(in:.whitespacesAndNewlines)
                let inventory = try await coordinator?.inventory()
                guard inventory?.failures.isEmpty != false else {
                    throw JoeyError.dependency("Restore the reported unreadable checkpoints and Refresh history before importing a new job. Existing readable jobs remain available.")
                }
                if let prior = try ProductionIntake.existingRequest(for: raw, content: content, mode: mode,
                    requests: (inventory?.jobs ?? jobs).map(\.request), archive: archive.isEmpty ? nil : archive,
                    archiveRoot: archiveRoot.isEmpty ? nil : archiveRoot, transcript: transcript.isEmpty ? nil : transcript) {
                    start(prior)
                    return
                }
                let source = try await lookup(raw)
                let request = try ProductionIntake.request(source:source,content:content,mode:mode,sharedProfile:content == .taxstone ? configuration?.taxstoneProfile : configuration?.profile,
                    archive:archive.isEmpty ? nil:archive,archiveRoot:archiveRoot.isEmpty ? nil:archiveRoot,transcript:transcript.isEmpty ? nil:transcript)
                // Fresh manual discovery shares locked compatible admission
                // with email; explicit imported/frozen requests retain identity.
                start(request,admitLink:{_ in})
            } catch {self.error = error.localizedDescription}
        }
    }
    private func saveJoe() throws {try Persistence.save(joeAutomation,to:root.appendingPathComponent("joe-automation.json"))}
    func scanJoe() {
        guard !scanningJoe else {return}
        scanningJoe = true
        Task {
            defer {scanningJoe = false}
            do {
                let episodes = try await recentJoeEpisodes()
                latestJoe = episodes.first
                let completed = Set(jobs.filter {$0.state == .completed && $0.hasRequiredCompletionEvidence && $0.request.productionWorkflow == .joeBudden}.map {$0.request.sourceID})
                joeAutomation.reconcile(episodes,completed:completed)
                joeStatus = episodes.isEmpty ? "No completed numbered episode found among the 30 recent uploads." : "Latest numbered episode from Joe Budden TV. Recent-upload check completed."
                joeAutomation.lastCheckError = nil
                joeAutomation.lastCheckDiagnostic = nil
                if automationStateReadable {try saveJoe()}
                resumeJoeQueue()
            } catch {
                let diagnostic = error.localizedDescription
                let message = networkDeniedPreview
                    ? "Episode check unavailable in this isolated preview; network access is intentionally denied."
                    : "Episode check unavailable. Check network connection and retry."
                joeStatus = message
                joeAutomation.lastCheckError = message
                joeAutomation.lastCheckDiagnostic = diagnostic
                do {if automationStateReadable {try saveJoe()}}
                catch {self.error = "Episode check result could not be saved; queued episodes remain unchanged. "+error.localizedDescription}
                // A feed outage must not discard already queued work.
                resumeJoeQueue()
            }
        }
    }
    func enableJoe() {
        guard !cancelling, automationStateReadable else {return}
        do {
            try joeAutomation.enable(after:latestJoe)
            try saveJoe()
            joeStatus = "Automatic processing enabled for episodes after \(joeAutomation.afterEpisode ?? 0)."
            resumeJoeQueue()
            scanJoe()
        } catch {joeAutomation.enabled = false;self.error = error.localizedDescription}
    }
    func pauseJoe() {
        joeAutomation.enabled = false
        // The Joe loop remains active while it lends its turn to email.
        // That turn owns discovery and the accepted task until it returns.
        let ownsTurn = automationRunning && !email.dispatching
        let queue = ownsTurn ? automationTask:nil, processing = ownsTurn ? task:nil
        queue?.cancel();processing?.cancel()
        do {try saveJoe()} catch {self.error = error.localizedDescription}
        guard ownsTurn else {
            joeStatus = "Automatic processing paused. Queue and accepted work retained."
            return
        }
        joeStatus = "Pausing automatic processing; queue and accepted work retained."
        let ownsCancellation = !cancelling
        if ownsCancellation {cancelling = true}
        Task {
            await processing?.value
            await queue?.value
            joeStatus = "Automatic processing paused. Queue and accepted work retained."
            if ownsCancellation && !libraryPauseInProgress {cancelling = false}
        }
    }
    func resumeJoeQueue(includeJoe: Bool = true) {
        if includeJoe && joeAutomation.enabled && automationStateReadable {joeResumeRequested = true}
        guard !removingJobs,!cancelling, !recovering, automationTask == nil,
              !busy, !libraryBusy, !preparingSource else {return}
        let emailReady = email.available && email.state.nextRequestedWork() != nil
        guard joeResumeRequested || emailReady else {return}
        let runJoe = joeResumeRequested;joeResumeRequested = false
        automationTask = Task {
            await runEmailItem()
            if runJoe {await runJoeQueue()}
            automationTask = nil
            if joeResumeRequested {resumeJoeQueue(includeJoe:false)}
        }
    }
    private func saveJoeQueueProgress() -> Bool {
        do {
            try saveJoe()
            return true
        } catch {
            joeAutomation.enabled = false
            self.error = "Automatic processing stopped: queue save failed. " + error.localizedDescription
            return false
        }
    }
    func runJoeQueue(interleaved: Bool = false) async {
        guard !cancelling, !automationRunning, !busy, (!libraryBusy || interleaved), !preparingSource else {return}
        automationRunning = true;defer {automationRunning = false}
        // One attempt per queued episode per pass; failures remain for the next
        // periodic check or explicit Resume. Independent episodes can continue.
        let queued = joeAutomation.queue
        guard !queued.isEmpty else {return}
        let first: Int
        if let previous = queued.firstIndex(where: {$0.id == joeAutomation.lastAttemptedEpisodeID}) {
            first = (previous + 1) % queued.count
        } else {
            first = queued.firstIndex(where: {$0.id == joeAutomation.nextInterleavedEpisodeID}) ?? 0
        }
        for offset in 0..<(interleaved ? 1 : queued.count) {
            guard joeAutomation.enabled, !Task.isCancelled, !busy else {break}
            let index = (first + offset) % queued.count
            let episode = queued[index]
            guard joeAutomation.queue.contains(where: {$0.id == episode.id}) else {continue}
            let prior = jobs.first {$0.request.sourceID == episode.id && $0.request.productionWorkflow == .joeBudden}
            // Persist the turn before lookup or processing. A restart can then
            // serve a newly queued peer even if the previous attempt never returned.
            joeAutomation.lastAttemptedEpisodeID = episode.id
            joeAutomation.nextInterleavedEpisodeID = queued[(index + 1) % queued.count].id
            guard saveJoeQueueProgress() else {break}
            if let prior,removedJobIDs.contains(prior.id) {continue}
            do {
                if prior?.state != .completed || prior?.hasRequiredCompletionEvidence != true {
                    let request: JobRequest
                    if let prior {request = prior.request}
                    else {
                        preparingSource = true
                        defer {preparingSource = false}
                        let source = try await SourceDiscovery.lookup(episode.url)
                        guard source.id == episode.id else {throw JoeyError.invalid("Queued episode identity changed")}
                        request = try ProductionIntake.request(source:source,content:.joeBudden,mode:.fullShow,sharedProfile:nil)
                    }
                    try Task.checkCancellation()
                    guard joeAutomation.enabled, !busy else {break}
                    start(request,automatic:true,waitForStorage:false)
                    if let processing = task {await waitForProcessing(processing)}
                }
                if let done = jobs.first(where:{$0.request.sourceID == episode.id && $0.request.productionWorkflow == .joeBudden}), done.state == .completed && done.hasRequiredCompletionEvidence {
                    joeAutomation.queue.removeAll {$0.id == episode.id}
                } else {
                    joeAutomation.lastError = jobs.first(where:{$0.request.sourceID == episode.id && $0.request.productionWorkflow == .joeBudden})?.error ?? "Episode remains incomplete; saved for retry."
                }
            } catch {
                if error is CancellationError {break}
                joeAutomation.lastError = error.localizedDescription
            }
            guard saveJoeQueueProgress() else {break}
            await runEmailItem(interleaved:interleaved)
        }
    }
    func refresh() async {
        guard let coordinator else {jobs = [];checkpointFailures = [];return}
        do {
            let inventory = try await coordinator.inventory()
            jobs = inventory.jobs;checkpointFailures = inventory.failures
            removedJobIDs = try JobQueue.removedIDs(root:root)
        } catch {self.error = error.localizedDescription}
    }
    func isRunning(_ job: JobRecord) -> Bool {
        if busy {return activeJobID == job.id}
        guard libraryBusy,!automationRunning,!email.dispatching,job.state != .completed,
              let sourceID = taxstoneLibrary.currentSourceID else {return false}
        return taxstoneLibrary.episodes.first {$0.id == sourceID}?.jobID == job.id
    }
    /// Persist intent before cancellation so completion callbacks and another
    /// app instance cannot dispatch the removed identity again.
    @discardableResult func removeJobs(_ ids: Set<String>) async -> Bool {
        guard !removingJobs,!cancelling else {return false}
        let known = ids.intersection(jobs.map(\.id))
        guard !known.isEmpty else {return false}
        removingJobs = true
        defer {removingJobs = false}
        do {
            try JobQueue.setRemoved(known,removed:true,root:root)
            removedJobIDs = try JobQueue.removedIDs(root:root)
        } catch {self.error = "Jobs could not be removed: " + error.localizedDescription;return false}
        if jobs.contains(where:{known.contains($0.id) && isRunning($0)}) {
            let processing = task
            let parent = libraryBusy && !email.dispatching ? libraryTask : (automationRunning && !email.dispatching ? automationTask : nil)
            cancel()
            await processing?.value
            await parent?.value
        }
        await refresh()
        return true
    }
    @discardableResult func restoreJobs(_ ids: Set<String>) -> Bool {
        guard !removingJobs else {return false}
        do {
            try JobQueue.setRemoved(ids.intersection(jobs.map(\.id)),removed:false,root:root)
            removedJobIDs = try JobQueue.removedIDs(root:root)
            return true
        } catch {self.error = "Jobs could not be restored: " + error.localizedDescription;return false}
    }
    func revealCheckpoint(_ failure: CheckpointFailure) {
        NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent("jobs").appendingPathComponent(failure.directoryID)])
    }
    /// Read current settings for every manual resume check. The coordinator
    /// repeats admission under its lock before any processing or provider write.
    func resumeIssue(for job: JobRecord) -> String? {
        do {
            let url = root.appendingPathComponent("settings.json")
            let config: Configuration = try Persistence.load(url)
            return config.resumeIssue(for:job)
        } catch {
            return "Saved production settings could not be read. Open Settings and restore the existing verified configuration, then Check Again."
        }
    }
    /// Numeric contract and identity comparisons are safe to display. Raw
    /// account names, upload-surface text and evidence paths stay out of logs.
    func resumeDiagnostics(for job: JobRecord) -> [String] {
        guard let config: Configuration = try? Persistence.load(root.appendingPathComponent("settings.json")),
              job.request.profile.driveOnlyJoe != true else {return []}
        let saved = job.request.profile
        guard let current = job.request.owner == .taxstone ? config.taxstoneProfile : config.profile else {
            return ["No owner-specific capability profile is configured."]
        }
        var details = ["Saved export canvas \(saved.width) × \(saved.height). Configured canvas \(current.width) × \(current.height)."]
        for (name,old,new) in [("X",saved.x,current.x),("Instagram",saved.instagram,current.instagram)] {
            guard let old, let new else {details.append("\(name) capability is missing.");continue}
            details.append("\(name) account \(old.account == new.account ? "matches" : "differs"). Upload surface \(old.surface == new.surface ? "matches" : "differs").")
            details.append("\(name) evidence expires \(ISO8601DateFormatter().string(from:new.validUntil)).")
            details.append("\(name) saved/current limits. Duration \(old.maxDuration)/\(new.maxDuration) s. File size \(old.maxBytes)/\(new.maxBytes) bytes. Width \(old.maxWidth)/\(new.maxWidth) px. Height \(old.maxHeight)/\(new.maxHeight) px. Frame rate \(old.maxFPS)/\(new.maxFPS) fps.")
        }
        details.append("Broader verified limits renew observations only. The saved export contract and accepted work stay bound to this job.")
        return details
    }
    @discardableResult func resume(_ job: JobRecord) -> JobAcceptance {
        guard !busy, !libraryBusy, !preparingSource, !cancelling, !automationRunning else {return .deferred}
        if let issue = resumeIssue(for:job) {
            error = issue
            return .unavailable
        }
        return start(job.request)
    }
    @discardableResult func start(_ request: JobRequest, automatic: Bool = false, waitForStorage: Bool = true,
                                 admitLink: (@Sendable (JobRequest) async throws -> Void)? = nil) -> JobAcceptance {
        guard !removingJobs,!cancelling, !busy, (!libraryBusy || automatic), (!automationRunning || automatic) else {return .deferred}
        guard let coordinator else {return .unavailable}
        processingGeneration += 1
        let generation = processingGeneration
        busy = true; error = nil
        activeJobID = jobs.first {$0.request == request}?.id
        if let activeJobID {selected = activeJobID}
        task = Task {
            defer {
                if processingGeneration == generation {
                    busy = false; activeJobID = nil;task = nil
                }
                if !automatic {resumeJoeQueue()}
            }
            do {
                let result = try await coordinator.run(request,waitForStorage:waitForStorage,admitLink:admitLink) { [weak self] job in
                    await self?.receive(job, generation:generation)
                }
                receive(result,select:true,generation:generation)
            } catch is CancellationError {
                // Expected user cancellation. Refresh the saved checkpoint below
                // without presenting cancellation as an application failure.
            } catch {self.error = error.localizedDescription}
            await refresh()
        }
        return .accepted
    }
    /// One explicitly requested email item per turn. Library/Joe loops offer the same
    /// turn between episodes, so no automation owns an unbounded media queue.
    func runEmailItem(interleaved: Bool = false, now: Date = Date()) async {
        guard !removingJobs,!cancelling, !busy, !preparingSource, (!libraryBusy || interleaved),
              email.available, !email.dispatching, let store = email.store else {return}
        let inventory: JobInventory
        do {
            guard let coordinator else {return}
            inventory = try await coordinator.inventory()
            try store.reconcile(inventory.jobs);email.publish()
        } catch {email.failedPersistence(error);return}
        guard let work = email.state.nextRequestedWork(now:now) else {return}
        email.dispatching = true;preparingSource = true
        defer {email.dispatching = false;preparingSource = false}
        // Consume the explicit intent before any external discovery. A crash
        // during lookup must return to a held item, not authorize another run.
        do {try store.updateWork(work.id,status:.running);email.publish()}
        catch {email.failedPersistence(error);return}
        do {
            var request = work.request
            if request == nil {
                guard inventory.failures.isEmpty else {
                    throw JoeyError.dependency("Unreadable checkpoint identities prevent admitting this email link. Restore the reported checkpoints and retry Process; saved mail and media are preserved.")
                }
                // Reuse a matching prior manual/automatic contract before
                // looking up mutable provider titles or constructing a new ID.
                if let prior = try ProductionIntake.existingRequest(for: work.source.url,
                    content: work.workflow.content, mode: work.workflow.mode, requests: inventory.jobs.map(\.request),
                    archiveRoot: work.workflow.archiveRoot.isEmpty ? nil : work.workflow.archiveRoot,
                    sharedProfile:work.workflow.content == .taxstone ? configuration?.taxstoneProfile:configuration?.profile) {request = prior}
                else {
                    let source = try await email.lookup(work.source.url)
                    guard source.id == work.source.id else {throw JoeyError.invalid("Email source identity changed during discovery")}
                    request = try ProductionIntake.request(source:source,content:work.workflow.content,mode:work.workflow.mode,
                        sharedProfile:work.workflow.content == .taxstone ? configuration?.taxstoneProfile:configuration?.profile,
                        archiveRoot:work.workflow.archiveRoot.isEmpty ? nil:work.workflow.archiveRoot)
                }
                try Task.checkCancellation()
                guard email.available, !cancelling else {throw CancellationError()}
            }
            guard email.available, !cancelling, let request else {throw CancellationError()}
            if let id = work.jobID,removedJobIDs.contains(id) {throw CancellationError()}
            try Task.checkCancellation()
            let admission: (@Sendable (JobRequest) async throws -> Void)?
            if work.request == nil {
                admission = { [weak self] accepted in
                    guard let self else {throw CancellationError()}
                    try await self.freezeEmail(work.id,request:accepted)
                }
            } else {admission = nil}
            let acceptance = start(request,automatic:true,admitLink:admission)
            guard acceptance == .accepted, let processing = task else {
                try store.updateWork(work.id,status:acceptance == .deferred ? .queued:.retryable,reason:"Processing owner is unavailable")
                if acceptance == .deferred {try store.requestProcessing(work.id,workflow:work.workflow)}
                email.publish();return
            }
            // Pausing intake never cancels an accepted media task. The existing
            // Cancel action still owns explicit media cancellation.
            await processing.value
            try store.reconcile(jobs)
            let current = store.state.work.first {$0.id == work.id}
            if current?.status != .completed && current?.status != .cancelled {
                try store.updateWork(work.id,status:.retryable,reason:jobs.first {$0.id == current?.jobID}?.error ?? error ?? "Job remains incomplete; accepted work retained")
            }
            email.publish()
        } catch is CancellationError {
            // No cursor or frozen request is discarded on discovery cancellation.
            do {try store.updateWork(work.id,status:.cancelled,reason:"Stopped; saved link and request retained");email.publish()}
            catch {email.failedPersistence(error)}
        } catch {
            do {try store.updateWork(work.id,status:.retryable,reason:error.localizedDescription);email.publish()}
            catch {email.failedPersistence(error)}
        }
    }
    private func freezeEmail(_ id: String, request: JobRequest) throws {
        try Task.checkCancellation()
        guard email.available, !cancelling, let store = email.store else {throw CancellationError()}
        do {try store.freeze(id,request:request);email.publish()}
        catch {email.failedPersistence(error);throw error}
    }
    func receive(_ job: JobRecord, select: Bool = false, generation: Int? = nil) {
        if let generation, generation != processingGeneration {return}
        if let existing = jobs.first(where:{$0.id == job.id}), existing.updatedAt > job.updatedAt {return}
        // Only the owned processing identity may claim activeJobID. A foreign
        // progress tick must not move Cancel/Import Link ownership.
        if busy, activeJobID == nil || activeJobID == job.id {activeJobID = job.id}
        jobs.removeAll {$0.id == job.id}; jobs.insert(job,at:0)
        // Progress ticks must not steal selection from another inspected job.
        // Explicit select marks acceptance/completion of a started request.
        if select || selected == nil || selected == job.id {selected = job.id}
    }
    func waitForProcessing(_ processing: Task<Void,Never>) async {
        // Awaiting an unstructured task does not propagate cancellation by itself.
        await withTaskCancellationHandler {
            await processing.value
        } onCancel: {
            processing.cancel()
        }
    }
    func cancel() {
        // Always stop library/Joe automation on cancel, even when email work is
        // interleaved. Email dispatch cancellation still runs below.
        if libraryBusy {pauseTaxstoneLibrary()}
        if automationRunning {pauseJoe()}
        let processing = task
        processing?.cancel()
        // A library or Joe pause already owns cancellation until its queue drains.
        guard !cancelling else {return}
        cancelling = true
        Task {await processing?.value;if !libraryPauseInProgress {cancelling = false}}
    }
    func refreshTaxstoneLibrary() {
        guard !cancelling, !busy, !libraryBusy, !preparingSource, let library else {return}
        libraryBusy = true
        libraryTask = Task {
            defer {libraryBusy = false;libraryTask = nil;resumeJoeQueue()}
            do {taxstoneLibrary = try await library.inventory {state in await self.receiveLibrary(state)}}
            catch {taxstoneLibrary.error = error.localizedDescription}
        }
    }
    func receiveLibrary(_ state: TaxstoneLibraryState) {taxstoneLibrary = state}
    func startTaxstoneLibrary() {
        guard !cancelling, !busy, !libraryBusy, !preparingSource, !automationRunning, let library else {return}
        libraryBusy = true
        libraryTask = Task {
            defer {libraryBusy = false;libraryTask = nil;resumeJoeQueue()}
            do {
                taxstoneLibrary = try await library.run(progress:{state in await self.receiveLibrary(state)},jobProgress:{job in await self.receive(job)},betweenEpisodes:{
                    await self.runEmailItem(interleaved:true)
                    await self.runJoeQueue(interleaved:true)
                })
            } catch {
                taxstoneLibrary = await library.snapshot()
                if !(error is CancellationError) {taxstoneLibrary.error = error.localizedDescription}
            }
            await refresh()
        }
    }
    func pauseTaxstoneLibrary() {
        guard !libraryPauseInProgress else {return}
        libraryPauseInProgress = true
        cancelling = true
        let processing = task, runningLibrary = libraryTask
        let runningJoe = automationRunning && !email.dispatching ? automationTask:nil
        // Joe can own the active task while the library is between episodes.
        // Stop its queue too, before any completion callback can restart it.
        if automationRunning {pauseJoe()}
        processing?.cancel()
        runningLibrary?.cancel()
        Task {
            await processing?.value
            await runningJoe?.value
            await runningLibrary?.value
            do {try await library?.pause();if let library {taxstoneLibrary = await library.snapshot()}}
            catch {self.error = error.localizedDescription}
            libraryPauseInProgress = false
            cancelling = false
        }
    }
    func chooseFile(_ completion: @escaping (String?) -> Void) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        // Do not nest a modal run loop inside a SwiftUI main-actor action.
        // File validation must be able to finish after that action returns.
        panel.begin { response in completion(response == .OK ? panel.url?.path : nil) }
    }
    func importJob() {
        chooseFile { [weak self] path in
            guard let self, let path else {return}
            do {let request: JobRequest = try Persistence.load(URL(fileURLWithPath:path)); self.start(request)}
            catch {self.error = error.localizedDescription}
        }
    }
    func saveProfile(_ profile: SharedProfile, owner: Owner = .dub) throws {
        try profile.validate()
        guard var config = configuration else {throw JoeyError.dependency("Local settings could not be loaded")}
        if owner == .taxstone {config.taxstoneProfile = profile} else {config.profile = profile}
        try Persistence.save(config,to:root.appendingPathComponent("settings.json"))
        configuration = config
    }
    func checkDelivery() {
        guard !checkingDelivery, let config = configuration else {return}
        checkingDelivery = true
        deliveryCheck = "Checking existing Drive connection and Master Link List…"
        Task {
            defer {checkingDelivery = false}
            do {
                let provider = try DriveDelivery(remote:config.rcloneRemote)
                let result = try await provider.preflight(tab:config.registerTab)
                deliveryCheck = result.keys.sorted().map { $0+": "+result[$0]! }.joined(separator:"\n")
                    + "\nRead access/schema checked. No upload or register write performed."
            } catch {deliveryCheck = error.localizedDescription}
        }
    }
    func localClipURL(_ job: JobRecord, _ clip: ClipRecord) -> URL? {
        let checkpoint = root.appendingPathComponent("jobs/").appendingPathComponent(job.id)
        guard let url = try? StorageManager.localMediaURL(checkpointDirectory:checkpoint,filename:clip.filename),
              FileManager.default.fileExists(atPath:url.path) else {return nil}
        return url
    }
    func revealClip(_ job: JobRecord, _ clip: ClipRecord) {
        guard let url = localClipURL(job,clip) else {return}
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    func importProfile() {
        chooseFile { [weak self] path in
            guard let self, let path else {return}
            do {
                let profile: SharedProfile = try Persistence.load(URL(fileURLWithPath:path)); try profile.validate()
                try self.saveProfile(profile)
            } catch {self.error = error.localizedDescription}
        }
    }
    func reveal(_ job: JobRecord) {NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent("jobs/"+job.id)])}
    func openClips(_ job: JobRecord) {
        if let folder = job.folderID, let url = URL(string:"https://drive.google.com/drive/folders/"+folder) {
            NSWorkspace.shared.open(url)
        } else {reveal(job)}
    }
    func hasReport(_ job: JobRecord) -> Bool {
        FileManager.default.fileExists(atPath:root.appendingPathComponent("jobs/"+job.id+"/RECONCILE.md").path)
    }
    func openReport(_ job: JobRecord) {
        let report = root.appendingPathComponent("jobs/"+job.id+"/RECONCILE.md")
        guard hasReport(job) else {error = "The report will be available after the first saved processing result.";return}
        NSWorkspace.shared.open(report)
    }
    func openSettings() {NSWorkspace.shared.open(root.appendingPathComponent("settings.json"))}
    func refreshStorage(clean: Bool = false) {
        guard !checkingStorage else {return}
        checkingStorage = true
        let storageRoot = root
        Task {
            defer {checkingStorage = false}
            do {
                let result = try await Task.detached {
                    let cleanup = clean ? try StorageManager.clean(root:storageRoot) : nil
                    return (try StorageManager.inspect(root:storageRoot),cleanup)
                }.value
                storage = result.0
                if let cleanup = result.1 {
                    storageMessage = "Removed \(cleanup.removedFiles) files, \(cleanup.removedBytes) measured bytes. Volume free-space change: \(cleanup.freeBytesAfter-cleanup.freeBytesBefore) bytes. " + cleanup.errors.joined(separator:"; ")
                }
            } catch {storageMessage = error.localizedDescription + ". Active work and protected files were preserved."}
        }
    }
    func setAutomaticCleanup(_ enabled: Bool) {
        do {
            var current = try Configuration.load(root:root,discoverTranscription:false)
            current.automaticCleanup = enabled
            try Persistence.save(current,to:root.appendingPathComponent("settings.json"))
            configuration = current
        } catch {storageMessage = error.localizedDescription}
    }
}
