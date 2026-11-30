import XCTest
import Darwin
@testable import JoeyCore
@testable import JoeyInterface

final class RecoveryRegressionTests: XCTestCase {
    @MainActor func testJoeQueueYieldsOnLowSpaceAndUsesSavedCursorAfterRestart() async throws {
        let root = try workspace()
        defer {try? FileManager.default.removeItem(at:root)}
        let episodes = (1...2).map { (number: Int) -> DiscoveredSource in
            DiscoveredSource(id:"youtube:abcdefghij\(number)",title:"Episode \(number)",
                url:"https://www.youtube.com/watch?v=abcdefghij\(number)",duration:600,
                channelID:SourceDiscovery.joeChannelID,episodeNumber:number)
        }
        var ids: [String] = []
        for episode in episodes {
            let request = try ProductionIntake.request(source:episode,content:.joeBudden,mode:.fullShow,sharedProfile:nil)
            let job = JobRecord(id:try request.stableID(),request:request)
            try Persistence.save(job,to:root.appendingPathComponent("jobs/\(job.id)/job.json"))
            ids.append(job.id)
        }
        let savedQueue = root.appendingPathComponent("joe-automation.json")
        func runPass(_ model: JobModel) async {
            let pass = Task {
                await StorageManager.$capacityOverride.withValue({0}) {
                    await model.runJoeQueue()
                }
            }
            let timeout = Task {
                try await Task.sleep(nanoseconds:5_000_000_000)
                pass.cancel()
            }
            defer {timeout.cancel()}
            await pass.value
        }
        let first = JobModel(root:root,startsAutomatically:false)
        first.joeAutomation.enabled = true
        first.joeAutomation.afterEpisode = 0
        first.joeAutomation.queue = [episodes[0]]
        await first.refresh()
        await runPass(first)
        let blocked = try XCTUnwrap(first.jobs.first { $0.id == ids[0] })
        XCTAssertNotNil(blocked.storageRequiredBytes)
        XCTAssertFalse(first.busy)
        XCTAssertNoThrow(try ProcessingLock(directory:root))

        let reopened = JobModel(root:root,startsAutomatically:false)
        reopened.joeAutomation = try Persistence.load(savedQueue)
        XCTAssertEqual(reopened.joeAutomation.lastAttemptedEpisodeID,episodes[0].id)
        reopened.joeAutomation.reconcile(episodes,completed:[])
        await reopened.refresh()
        await runPass(reopened)
        // Both attempts checkpoint low space. The newly discovered episode went
        // first, then the older one received one retry before this pass ended.
        XCTAssertEqual(reopened.selected,ids[0])
        XCTAssertTrue(reopened.jobs.allSatisfy { $0.storageRequiredBytes != nil && $0.clips.isEmpty })
        let final: JoeAutomationState = try Persistence.load(savedQueue)
        XCTAssertEqual(final.queue.map(\.id),episodes.map(\.id))
        XCTAssertEqual(final.nextInterleavedEpisodeID,episodes[1].id)
        XCTAssertNoThrow(try ProcessingLock(directory:root))
    }

    func testHistoricalAcceptedDurationRetainsSavedHardLimitWithoutNewEncodingMargin() async throws {
        let root = try workspace()
        defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.profile.x!.surface = "Buffer X video"
        request.profile.instagram!.surface = "Buffer Instagram Reel"
        request.profile.x!.maxDuration = 140
        request.profile.instagram!.maxDuration = 140
        var (saved,directory) = try completed(request,root:root)
        saved.source!.duration = 140
        saved.transcript!.duration = 140
        saved.transcript!.segments[0].end = 140
        saved.clips[0].intervals = [Interval(0,140)]
        saved.clips[0].measuredDuration = 140
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        XCTAssertThrowsError(try DurationPolicy(profile:request.profile).validateMeasured(140,expected:140),
            "New exports retain their measured ceiling margin")
        XCTAssertTrue(saved.hasRequiredCompletionEvidence)
        let result = try await Coordinator(root:root).run(request)
        XCTAssertEqual(result.state,.completed,result.error ?? "")
        XCTAssertEqual(result.clips[0].sha256,saved.clips[0].sha256)
        var outside = saved
        outside.clips[0].measuredDuration = 140.001
        XCTAssertFalse(outside.hasRequiredCompletionEvidence,"A historical receipt cannot exceed its saved hard ceiling")
    }

    func testNoncompletedAcceptedPlanRejectionPreservesCompanionsOnRepeatedResume() async throws {
        let root = try workspace()
        defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed
        saved.clips[0].intervals = [Interval(0,50)]
        let files = try Records.write(job:saved,directory:directory)
        let before = try files.map {($0,try Data(contentsOf:$0))}
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        for _ in 0..<2 {
            let result = try await Coordinator(root:root).run(request)
            XCTAssertEqual(result.state,.qaPassed)
            XCTAssertEqual(result.stage,"accepted plan verification")
            for (file,data) in before {XCTAssertEqual(try Data(contentsOf:file),data,file.lastPathComponent)}
        }
    }

    func testCompletedReopenRejectsConflictingHighlightCounts() async throws {
        for fixed in [false,true] {
            let root = try workspace()
            defer {try? FileManager.default.removeItem(at:root)}
            var request = try joeRequest(root:root)
            request.productionWorkflow = .link
            request.profile = try Fixtures.landscapeProfile(dir:root)
            request.mode = .highlights
            request.requestedCount = 2
            request.fixedIntervals = fixed ? [Interval(0,100)] : nil
            let (saved,_) = try completed(request,root:root)
            XCTAssertFalse(saved.hasRequiredCompletionEvidence)
            let result = try await Coordinator(root:root).run(request)
            XCTAssertNotEqual(result.state,.completed)
        }
    }

    func testCompletedReopenEnforcesSavedByteCeilingIncludingEquality() async throws {
        for allowed in [Int64(1),Int64(44)] {
            let root = try workspace()
            defer {try? FileManager.default.removeItem(at:root)}
            var request = try Fixtures.request(dir:root,path:"unused")
            request.profile.x!.maxBytes = allowed
            request.profile.instagram!.maxBytes = allowed
            let (saved,_) = try completed(request,root:root)
            XCTAssertEqual(saved.clips[0].bytes,44)
            XCTAssertEqual(saved.hasRequiredCompletionEvidence,allowed == 44)
            let result = try await Coordinator(root:root).run(request)
            XCTAssertEqual(result.state == .completed,allowed == 44,result.error ?? "")
        }
    }

    func testValidHistoricalPortraitContractReopensWithoutApplyingNewRenderRecipe() async throws {
        let root = try workspace()
        defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.profile = try Fixtures.profile(dir:root)
        var (saved,directory) = try completed(request,root:root)
        saved.clips[0].qa!.checks["framing"] = "Source 720x1280; effective picture 720x1280 inside 720x1280, no quality-upscale claim"
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let result = try await Coordinator(root:root).run(request)
        XCTAssertEqual(result.state,.completed,result.error ?? "")
        XCTAssertEqual(result.clips[0].sha256,saved.clips[0].sha256)
    }

    func testAcceptedPlanBindingRejectsChangedSourceProfileQAAndIntervals() throws {
        let root = try workspace()
        defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let (saved,_) = try completed(request,root:root)
        var bound = saved
        bound.acceptedPlanSHA256 = try bound.acceptancePlanHash()
        XCTAssertTrue(bound.hasRequiredCompletionEvidence)
        for fault in ["source", "profile", "qa", "interval", "title"] {
            var changed = bound
            switch fault {
            case "source": changed.source!.duration = 101
            case "profile": changed.request.profile.x!.maxFPS = 31
            case "qa": changed.clips[0].qa!.checks["changed"] = "Different QA input"
            case "interval": changed.clips[0].intervals = [Interval(0,50),Interval(50,100)]
            default: changed.clips[0].title = "Revised title requires reconciled evidence"
            }
            XCTAssertFalse(changed.hasRequiredCompletionEvidence,fault)
        }
        var wrongHash = saved
        wrongHash.request.expectedSourceSHA256 = String(repeating:"b",count:64)
        XCTAssertFalse(wrongHash.hasRequiredCompletionEvidence)
        var wrongDuration = saved
        wrongDuration.request.expectedDuration = 200
        XCTAssertFalse(wrongDuration.hasRequiredCompletionEvidence)
    }

    func testLegitimateRevisedFractionalPlanReopensWithManifestAndWithoutCache() async throws {
        let root = try workspace()
        defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        var (saved,directory) = try completed(request,root:root)
        saved.clips[0].intervals = [Interval(0,37.125),Interval(37.125,100)]
        saved.acceptedPlanSHA256 = try saved.acceptancePlanHash()
        var manifestJob = saved
        manifestJob.state = .filed
        _ = try Records.write(job:manifestJob,directory:directory)
        let manifest = directory.appendingPathComponent("clip_manifest.json")
        saved.companions[manifest.lastPathComponent]!.sha256 = try Integrity.sha256(manifest)
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let first = try await Coordinator(root:root).run(request)
        XCTAssertEqual(first.state,.completed,first.error ?? "")
        let before = try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename))
        try FileManager.default.removeItem(at:manifest)
        try FileManager.default.removeItem(at:URL(fileURLWithPath:saved.source!.path))
        let offline = try await Coordinator(root:root).run(request)
        XCTAssertEqual(offline.state,.completed,offline.error ?? "")
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),before)
        try FileManager.default.removeItem(at:directory.appendingPathComponent(saved.clips[0].filename))
        let evicted = try await Coordinator(root:root).run(request)
        XCTAssertEqual(evicted.state,.completed,evicted.error ?? "")
        XCTAssertEqual(evicted.clips[0].drive,first.clips[0].drive)
    }

    func testCompletedReopenPreservesConflictingManifest() async throws {
        let root = try workspace()
        defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        var (saved,directory) = try completed(request,root:root)
        var stale = saved
        stale.clips[0].intervals = [Interval(0,50)]
        _ = try Records.write(job:stale,directory:directory)
        let manifest = directory.appendingPathComponent("clip_manifest.json")
        let bytes = try Data(contentsOf:manifest)
        saved.companions[manifest.lastPathComponent]!.sha256 = try Integrity.sha256(manifest)
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let result = try await Coordinator(root:root).run(request)
        XCTAssertNotEqual(result.state,.completed)
        XCTAssertEqual(try Data(contentsOf:manifest),bytes)
        XCTAssertFalse(result.resumesAutomatically)
        let retried = try await Coordinator(root:root).run(request)
        XCTAssertNotEqual(retried.state,.completed)
        XCTAssertEqual(try Data(contentsOf:manifest),bytes)
        XCTAssertFalse(retried.resumesAutomatically)
        // Restoring independently verified original evidence permits a local
        // reconciliation retry without a render, upload or approval gate.
        var corrected = saved
        corrected.state = .filed
        _ = try Records.write(job:corrected,directory:directory)
        saved.companions[manifest.lastPathComponent]!.sha256 = try Integrity.sha256(manifest)
        saved.state = .qaPassed
        saved.completionReconciliationRequired = true
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let reconciled = try await Coordinator(root:root).run(request)
        XCTAssertEqual(reconciled.state,.completed,reconciled.error ?? "")
        XCTAssertNil(reconciled.completionReconciliationRequired)
    }

    func testCompletedReopenRejectsReducedCoverageAndChangedNumbering() async throws {
        for fault in ["omitted-source-half", "clip-number-seven", "duplicate-name", "duplicate-number"] {
            let root = try workspace()
            defer {try? FileManager.default.removeItem(at:root)}
            let request = try Fixtures.request(dir:root,path:"unused")
            var (saved,directory) = try completed(request,root:root)
            if fault == "omitted-source-half" {saved.clips[0].intervals = [Interval(0,50)]}
            if fault == "clip-number-seven" {saved.clips[0].id = 7}
            if fault.hasPrefix("duplicate") {
                saved.clips[0].intervals = [Interval(0,50)]
                var second = saved.clips[0]
                second.id = fault == "duplicate-number" ? 1 : 2
                second.intervals = [Interval(50,100)]
                if fault == "duplicate-number" {second.filename = "second.mp4"}
                second.drive!.id = "second-synthetic-drive-id"
                second.drive!.name = second.filename
                saved.clips.append(second)
                saved.registerRows.append("second-fixture-row")
            }
            try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
            let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
            let before = try Data(contentsOf:directory.appendingPathComponent(saved.clips[0].filename))
            XCTAssertFalse(saved.hasRequiredCompletionEvidence,fault)
            let result = try await Coordinator(root:root).run(request)
            XCTAssertNotEqual(result.state,.completed,fault)
            XCTAssertEqual(result.clips,persisted.clips,fault)
            XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent(saved.clips[0].filename)),before,fault)
        }
    }

    func testIncompleteNativeJobWithUnsupportedDimensionsCannotResumeProviderWrites() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.profile = try Fixtures.profile(dir:root) // X permits only 720 pixels wide.
        request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
        let output = directory.appendingPathComponent(saved.clips[0].filename)
        let before = try Integrity.sha256(output)
        let provider = RecoveryDelivery()
        let coordinator = try Coordinator(root:root)
        let result = try await Coordinator.$deliveryOverride.withValue(provider) {try await coordinator.run(request)}
        XCTAssertTrue(result.error?.contains("1920×1080") == true,result.error ?? "Missing capability rejection")
        let calls = await provider.calls
        XCTAssertEqual(calls,0,"Accepted legacy QA cannot authorize an out-of-contract archive or upload")
        XCTAssertEqual(result.state,.qaPassed)
        XCTAssertEqual(result.clips[0].qa,persisted.clips[0].qa)
        XCTAssertEqual(try Integrity.sha256(output),before)
        XCTAssertTrue(result.companions.isEmpty)
    }

    func testAcceptedHistoricalCanvasRecoveryUsesActualBytesAndSavedLimits() async throws {
        for width in [720,1920] {
            let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
            var request = try Fixtures.request(dir:root,path:"unused")
            request.profile = try Fixtures.profile(dir:root);request.fileToDrive = true
            var (saved,directory) = try completed(request,root:root)
            let original = URL(fileURLWithPath:saved.source!.path)
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y","-f","lavfi","-i","testsrc2=s=320x180:r=30:d=2","-an","-c:v","libx264","-pix_fmt","yuv420p",original.path])
            saved.source = try await Media.inspect(original,request:request)
            let output = directory.appendingPathComponent(saved.clips[0].filename)
            let height = width == 720 ? 1280 : 1080
            _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-y","-i",original.path,"-vf","scale=320:180,pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2","-an","-c:v","libx264","-preset","ultrafast","-pix_fmt","yuv420p",output.path])
            let hash = try Integrity.sha256(output), probe = try await Media.probe(output)
            saved.clips[0].sha256 = hash;saved.clips[0].qa!.outputSHA256 = hash
            saved.clips[0].qa!.checks = ["historical_fixture":"Generated pre-landscape acceptance; dimensions must be measured"]
            saved.clips[0].bytes = Int64(try Data(contentsOf:output).count)
            saved.clips[0].intervals = [Interval(0,2)];saved.clips[0].measuredDuration = probe.duration
            saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
            saved.transcript = Transcript(sourceID:request.sourceID,sourceSHA256:saved.source!.sha256,duration:2,engine:"Synthetic regression",segments:[TranscriptSegment(start:0,end:2,text:"Generated color bars.")])
            saved.state = .qaPassed;saved.acceptedPlanSHA256 = try saved.acceptancePlanHash()
            try Persistence.save(saved.transcript,to:directory.appendingPathComponent("transcript.json"))
            try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
            let before: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
            let provider = RecoveryDelivery()
            let result = try await Coordinator.$deliveryOverride.withValue(provider) {
                try await Coordinator(root:root).run(request) {job in
                    XCTAssertFalse(job.stage.hasPrefix("render clip") || job.stage.hasPrefix("QA clip"))
                    if job.stage == "Drive folder",job.error == nil {throw JoeyError.failed("Synthetic filing unavailable")}
                }
            }
            XCTAssertEqual(result.state,.qaPassed,result.error ?? "")
            XCTAssertEqual(result.stage,width == 720 ? "Drive folder" : "accepted export verification",result.error ?? "")
            if width == 720 {XCTAssertEqual(result.error,"Synthetic filing unavailable")}
            else {XCTAssertTrue(result.error?.contains("1920×1080") == true,result.error ?? "")}
            XCTAssertEqual(try result.request.identityData(),try request.identityData())
            XCTAssertEqual(result.clips,before.clips)
            XCTAssertEqual(try Integrity.sha256(output),hash)
            let calls = await provider.calls;XCTAssertEqual(calls,width == 720 ? 1 : 0,"Only the supported output may reach mocked archive/delivery")
            if width == 720 {
                XCTAssertNil(Configuration().resumeIssue(for:before))
                let interrupted = try await Coordinator.$deliveryOverride.withValue(provider) {
                    try await Coordinator(root:root).run(request) {job in
                        XCTAssertFalse(job.stage.hasPrefix("render clip") || job.stage.hasPrefix("QA clip"))
                    }
                }
                XCTAssertEqual(interrupted.state,.qaPassed)
                XCTAssertEqual(interrupted.clips[0].qa,before.clips[0].qa)
                // The existing delivery fixture loses its first upload reply.
                // Retry must reconcile that committed identity, never rerender.
                let recovered = try await Coordinator.$deliveryOverride.withValue(provider) {
                    try await Coordinator(root:root).run(request) {job in
                        XCTAssertFalse(job.stage.hasPrefix("render clip") || job.stage.hasPrefix("QA clip"))
                    }
                }
                XCTAssertEqual(recovered.state,.completed,recovered.error ?? "")
                XCTAssertEqual(recovered.id,saved.id)
                XCTAssertEqual(recovered.clips[0].qa,before.clips[0].qa)
                XCTAssertFalse(FileManager.default.fileExists(atPath:output.path),"Newly completed delivery evicts its redundant Joey-owned clip")
                XCTAssertTrue(recovered.hasRequiredCompletionEvidence)
            }
        }
    }

    func testAcceptedAudioRecoveryDoesNotResolveArtworkOrRerender() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.source!.kind = .audio;saved.state = .qaPassed;saved.companions = [:]
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery()
        let result = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request) {job in
                if job.stage.hasPrefix("render clip") || job.stage.hasPrefix("QA clip") {
                    XCTFail("Accepted audio must not render or repeat QA")
                }
                if job.stage == "Drive folder",job.error == nil {throw CancellationError()}
            }
        }
        XCTAssertEqual(result.stage,"Drive folder",result.error ?? "")
        XCTAssertEqual(result.state,.cancelled)
        let artworkCalls = await provider.artworkCalls
        XCTAssertEqual(artworkCalls,0)
        XCTAssertEqual(result.clips,persisted.clips)
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
    }

    func testRequiredAudioRenderValidatesSavedArtworkAndPreservesAcceptedClips() async throws {
        for fault in ["none","owner","episode","changed","malformed","missing"] {
            let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
            var request = try Fixtures.request(dir:root,path:"unused")
            request.owner = .taxstone;request.fileToDrive = true
            var (saved,directory) = try completed(request,root:root)
            saved.source!.kind = .audio;saved.state = .qaPassed;saved.companions = [:]
            saved.clips.append(ClipRecord(id:2,title:"Pending synthetic",intervals:[Interval(50,100)],filename:"pending.mp4"))
            let artFile = directory.appendingPathComponent("approved-art.fixture")
            try Data("Synthetic artwork identity, never decoded by this admission test".utf8).write(to:artFile)
            var art = Artwork(owner:.taxstone,sourceID:saved.source!.id,driveID:"synthetic-art",file:EvidenceFile(path:artFile.path,sha256:try Integrity.sha256(artFile),basis:"Synthetic admission fixture"))
            if fault == "owner" {art.owner = .dub}
            if fault == "episode" {art.sourceID = "other-episode"}
            let receipt = directory.appendingPathComponent("artwork.json")
            if fault != "missing" {try Persistence.save(art,to:receipt)}
            if fault == "malformed" {try Data("{malformed".utf8).write(to:receipt)}
            if fault == "changed" {try Data("Changed synthetic bytes".utf8).write(to:artFile)}
            let priorReceipt = try? Data(contentsOf:receipt)
            try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
            let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
            let provider = RecoveryDelivery()
            let result = try await Coordinator.$deliveryOverride.withValue(provider) {
                try await Coordinator(root:root).run(request) {job in
                    if job.stage == "render clip 2",job.error == nil {throw CancellationError()}
                }
            }
            let artworkCalls = await provider.artworkCalls
            XCTAssertEqual(artworkCalls,fault == "missing" ? 1:0,fault)
            XCTAssertEqual(result.stage,fault == "none" ? "render clip 2":"artwork",fault)
            XCTAssertEqual(result.state,fault == "none" ? .cancelled:.failed,fault)
            XCTAssertEqual(result.clips[0],persisted.clips[0],fault)
            XCTAssertEqual(try? Data(contentsOf:receipt),priorReceipt,fault)
            XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
        }
    }

    func testSavedRegisterReceiptsRequireExactAcceptedDriveIdentities() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let (saved,directory) = try completed(request,root:root)
        let id = try XCTUnwrap(saved.clips[0].drive?.id)
        XCTAssertTrue(saved.hasRequiredCompletionEvidence)
        for invalid in ["unrelated", "Master Library!2:other-id", "Master Library!0:\(id)",
                        "Master Library!1:\(id)", "!2:\(id)", "Master Library!A2:\(id)",
                        "Master Library!2:", "Master Library!2:\(id):extra"] {
            var changed = saved;changed.registerRows = [invalid]
            XCTAssertFalse(changed.hasRequiredCompletionEvidence,invalid)
        }
        var duplicate = saved
        duplicate.clips[0].intervals = [Interval(0,50)];duplicate.clips[0].measuredDuration = 50
        var second = duplicate.clips[0]
        second.id = 2;second.filename = "second.mp4";second.intervals = [Interval(50,100)]
        second.drive!.id = "second-drive-id";second.drive!.name = second.filename
        duplicate.clips.append(second)
        duplicate.registerRows = ["Master Library!2:\(id)","Master Library!3:\(id)"]
        XCTAssertFalse(duplicate.hasRequiredCompletionEvidence,"Distinct row strings cannot repeat a clip identity")
        duplicate.registerRows = ["Master Library!2:\(id)","Master Library!2:second-drive-id"]
        XCTAssertFalse(duplicate.hasRequiredCompletionEvidence,"One row cannot identify two clips")
        duplicate.registerRows = ["Master Library!2:\(id)","Master Library!3:second-drive-id"]
        XCTAssertTrue(duplicate.hasRequiredCompletionEvidence)
        let provider = RecoveryDelivery()
        let before = try Data(contentsOf:directory.appendingPathComponent(saved.clips[0].filename))
        let result = try await Coordinator.$deliveryOverride.withValue(provider) {try await Coordinator(root:root).run(request)}
        XCTAssertEqual(result.state,.completed,result.error ?? "")
        XCTAssertEqual(result.registerRows,saved.registerRows)
        let calls = await provider.calls;XCTAssertEqual(calls,0)
        XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent(saved.clips[0].filename)),before)
    }

    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return try StorageManager.canonicalRoot(root)
    }
    private func legacyID(_ request: JobRequest) throws -> String {
        request.owner.rawValue + "-" + String(Integrity.textHash(String(decoding:try Persistence.encoder.encode(request),as:UTF8.self)).prefix(24))
    }
    private func source(_ request: JobRequest) -> SourceRecord {
        SourceRecord(id:request.sourceID,owner:request.owner,title:request.title,originalURL:request.originalURL,path:"unused synthetic source",bytes:1,
            sha256:request.expectedSourceSHA256 ?? String(repeating:"a",count:64),duration:100,width:720,height:1280,fps:30,
            hasAudio:false,kind:.nativeVideo,streams:[],authorizationBasis:"Synthetic regression only",classificationEvidence:"Synthetic fixture")
    }
    private func renew(_ request: JobRequest, in root: URL) throws -> JobRequest {
        let proof = root.appendingPathComponent("renewed-proof.txt")
        try Data("New synthetic account observation; no provider access".utf8).write(to:proof)
        let evidence = EvidenceFile(path:proof.path,sha256:try Integrity.sha256(proof),basis:"Synthetic renewal")
        var renewed = request
        renewed.profile.x!.checkedAt = Date().addingTimeInterval(-5)
        renewed.profile.instagram!.checkedAt = Date().addingTimeInterval(-5)
        renewed.profile.x!.validUntil = Date().addingTimeInterval(7200)
        renewed.profile.instagram!.validUntil = Date().addingTimeInterval(7200)
        renewed.profile.x!.accountEvidence = evidence
        renewed.profile.instagram!.accountEvidence = evidence
        return renewed
    }
    private func completed(_ request: JobRequest, root: URL) throws -> (JobRecord, URL) {
        var job = JobRecord(id:try legacyID(request),request:request)
        let directory = root.appendingPathComponent("jobs/"+job.id)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let output = directory.appendingPathComponent("accepted.mp4")
        try Data("Synthetic accepted bytes; not playable media".utf8).write(to:output)
        let hash = try Integrity.sha256(output)
        let bytes = Int64(try Data(contentsOf:output).count)
        let receipt = DriveReceipt(id:"synthetic_clip_id_123456789",name:output.lastPathComponent,parent:"synthetic_folder_123456789",
            bytes:bytes,md5:try Integrity.md5(output),sha256:hash,url:"https://example.invalid/synthetic",permissions:["user:owner"],verifiedAt:Date())
        job.source = source(request)
        let original = directory.appendingPathComponent("original.mp4")
        try Data("Synthetic original identity".utf8).write(to:original)
        job.source!.path = original.path;job.source!.sha256 = try Integrity.sha256(original)
        job.source!.bytes = Int64(try Data(contentsOf:original).count)
        let archive = try syntheticArchiveReceipt(source:job.source!,request:request)
        job.source!.archiveReference = archive.url;job.source!.archiveReceipt = archive
        job.transcript = Transcript(sourceID:request.sourceID,sourceSHA256:job.source!.sha256,duration:100,engine:"Synthetic fixture",
            segments:[TranscriptSegment(start:0,end:100,text:"Synthetic complete source.")])
        job.planningBasis = .transcriptAssisted
        job.folderID = receipt.parent
        job.clips = [ClipRecord(id:1,title:"Synthetic",intervals:[Interval(0,100)],filename:output.lastPathComponent,
            measuredDuration:request.productionWorkflow == .joeBudden ? 107.3 : 100,bytes:bytes,sha256:hash,qa:QAReport(checkedAt:Date(),checks:["framing":"Source 720x1280; effective picture 608x1080 inside 1920x1080, no quality-upscale claim"],outputSHA256:hash,passed:true,
                limitations:["Synthetic checkpoint fixture; no media or provider acceptance"]),drive:receipt)]
        let destination = try DestinationResolver.resolve(source:job.source!,request:request,asset:.clip)
        job.clips[0].drive!.destination = destination
        job.clips[0].drive!.permissionFingerprint = String(repeating:"a",count:64)
        for name in Records.companionNames(source:job.source!) {
            var companion = job.clips[0].drive!;companion.name = name;companion.id = "synthetic_"+name
            job.companions[name] = companion
        }
        if request.owner == .dub {
            job.registerRows = ["Master Library!2:\(receipt.id)"]
        } else {
            let values = try Records.taxstoneRegisterValues(job:job,clip:job.clips[0])
            let row = TaxstoneRegisterRowReceipt(clipID:1,rowNumber:2,driveID:receipt.id,
                clipSHA256:hash,clipBytes:bytes,values:values,rowDigest:TaxstoneRegisterContract.rowDigest(values))
            job.taxstoneRegisterEvidence = TaxstoneRegisterEvidence(spreadsheetID:TaxstoneRegisterContract.spreadsheetID,
                tab:TaxstoneRegisterContract.tab,sourceID:job.source!.id,sourceSHA256:job.source!.sha256,
                folderID:receipt.parent,schema:TaxstoneRegisterContract.headers,rows:[row],rowsReadBack:1,
                sourceRowsAfterWrite:1,readbackDigest:TaxstoneRegisterContract.readbackDigest([row]),observedAt:Date(),
                provenance:.nativeReconciliation)
        }
        job.state = .completed;job.stage = "complete"
        try Persistence.save(job.transcript,to:directory.appendingPathComponent("transcript.json"))
        try Persistence.save(job,to:directory.appendingPathComponent("job.json"))
        return (job,directory)
    }
    private func joeRequest(root: URL) throws -> JobRequest {
        var request = try Fixtures.request(dir:root,path:"unused")
        request.localPath = nil;request.sourceID = "youtube:abcdefghijk"
        request.originalURL = "https://www.youtube.com/watch?v=abcdefghijk"
        request.productionWorkflow = .joeBudden;request.profile = .joeBuddenDrive;request.fileToDrive = true
        return request
    }
    private func writeLegacyRetentionReceipt(_ job: JobRecord, directory: URL, removalStarted: Bool) throws -> Data {
        var ds = stat(),fs = stat()
        guard lstat(directory.path,&ds) == 0,lstat(job.source!.path,&fs) == 0 else {throw JoeyError.failed("Fixture source missing")}
        let receipt: [String:Any] = [
            "version":1,"jobID":job.id,"sourceID":job.source!.id,
            "directoryInode":UInt64(ds.st_ino),"directoryDevice":ds.st_dev,
            "file":["name":"original.mp4","bytes":job.source!.bytes,"inode":UInt64(fs.st_ino),
                    "device":fs.st_dev,"sha256":job.source!.sha256],
            "removalStarted":removalStarted]
        let data = try JSONSerialization.data(withJSONObject:receipt,options:[.sortedKeys])
        try data.write(to:directory.appendingPathComponent("source-retention.json"))
        return data
    }
    func testJoeArchivesOriginalBeforeTranscriptionWithoutRequiringClipBranding() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try joeRequest(root:root)
        var (saved,directory) = try completed(request,root:root)
        saved.state = .processing;saved.source!.archiveReference = nil;saved.source!.archiveReceipt = nil
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery()
        let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
        let result = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request) {job in
                if job.stage == "transcription",job.error == nil {
                    XCTAssertEqual(job.source?.archiveReference,"https://drive.google.com/file/d/synthetic_archive_123456789/view")
                    throw JoeyError.failed("Intentional test stop before transcription or rendering")
                }
            }
        }
        XCTAssertEqual(result.source?.archiveReference,"https://drive.google.com/file/d/synthetic_archive_123456789/view")
        XCTAssertEqual(result.error,"Intentional test stop before transcription or rendering")
        XCTAssertEqual(result.clips,persisted.clips)
        XCTAssertEqual(try Integrity.sha256(URL(fileURLWithPath:saved.source!.path)),saved.source!.sha256)
    }
    func testJoeArchiveRestorationReopensLegacyJobAndPreservesRegisteredSource() async throws {
        for removalStarted in [false,true] {
            let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
            var legacy = try joeRequest(root:root);legacy.archiveRootID = "1IIYLVDhCvwf5ZoMb0aM5vpSCe-eMCmyK"
            let (saved,directory) = try completed(legacy,root:root)
            let receipt = try writeLegacyRetentionReceipt(saved,directory:directory,removalStarted:removalStarted)
            var current = legacy;current.archiveRootID = nil
            let coordinator = try Coordinator(root:root)
            for _ in 0..<2 {
                let opened = try await coordinator.run(current)
                XCTAssertEqual(opened.id,saved.id);XCTAssertEqual(opened.state,.completed)
                XCTAssertEqual(try Integrity.sha256(URL(fileURLWithPath:saved.source!.path)),saved.source!.sha256)
                XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
                XCTAssertTrue(FileManager.default.fileExists(atPath:directory.appendingPathComponent("transcript.json").path))
                XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent("source-retention.json")),receipt)
            }
            let jobs = try await coordinator.jobs();XCTAssertEqual(jobs.count,1)
        }
    }
    func testScratchCleanupPreservesJoeOriginalsAndHistoricalRetentionReceipts() throws {
        for removalStarted in [false,true] {
            let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
            let (saved,directory) = try completed(joeRequest(root:root),root:root)
            let receipt = try writeLegacyRetentionReceipt(saved,directory:directory,removalStarted:removalStarted)
            let result = try StorageManager.clean(root:root)
            XCTAssertEqual(result.removedFiles,0)
            XCTAssertEqual(try Integrity.sha256(URL(fileURLWithPath:saved.source!.path)),saved.source!.sha256)
            XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent("source-retention.json")),receipt)
        }
    }
    func testFilingCompletionRequiresParentsRegistersAndFinalReadback() async throws {
        for fault in ["none","parent","register","final-readback"] {
            let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
            var request = try Fixtures.request(dir:root,path:"unused");request.fileToDrive = true
            var (saved,directory) = try completed(request,root:root)
            saved.state = .qaPassed;saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
            try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
            let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
            let provider = RecoveryDelivery(filingFault:fault)
            let coordinator = try Coordinator(root:root)
            let first = try await Coordinator.$deliveryOverride.withValue(provider) {try await coordinator.run(request)}
            XCTAssertEqual(first.state,.qaPassed,"Lost upload response must retain accepted QA")
            let final = try await Coordinator.$deliveryOverride.withValue(provider) {try await coordinator.run(request)}
            XCTAssertEqual(final.state,fault == "none" ? .completed : .qaPassed,final.error ?? fault)
            XCTAssertEqual(final.hasRequiredCompletionEvidence,fault == "none" || fault == "final-readback")
            XCTAssertEqual(JobPresentation(job:final).completed,fault == "none")
            XCTAssertEqual(final.clips[0].qa,persisted.clips[0].qa,"Filing failure must not rerender or replace accepted QA")
            if fault == "none" {
                XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent(saved.clips[0].filename).path))
            } else {
                XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
            }
            let creations = await provider.clipCreations
            XCTAssertEqual(creations,1,"Interrupted filing must not create a second media file")
        }
    }

    func testSplitWorkspaceFilesNewMediaAndReopensAfterVerifiedEviction() async throws {
        let root = try workspace(), volume = try workspace()
        defer {
            try? FileManager.default.removeItem(at:root)
            try? FileManager.default.removeItem(at:volume)
        }
        let generated = root.appendingPathComponent("fixture.mp4")
        _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-f","lavfi","-i","testsrc2=s=320x180:r=30:d=2",
            "-an","-c:v","libx264","-pix_fmt","yuv420p",generated.path])
        var request = try Fixtures.request(dir:root,path:generated.path)
        request.localPath = nil
        request.originalURL = "https://x.com/i/broadcasts/synthetic"
        request.sourceID = "x:broadcast:synthetic"
        request.archiveReference = "https://drive.google.com/file/d/synthetic_archive_123456789/view"
        request.expectedSourceSHA256 = try Integrity.sha256(generated)
        request.fileToDrive = true
        let suppliedTranscript = root.appendingPathComponent("supplied.json")
        try Persistence.save(Transcript(sourceID:request.sourceID,sourceSHA256:try Integrity.sha256(generated),duration:2,
            engine:"Synthetic test only",segments:[TranscriptSegment(start:0,end:2,text:"Complete generated fixture.")]),to:suppliedTranscript)
        request.transcriptPath = suppliedTranscript.path
        let provider = RecoveryDelivery(archivedSourceBytes:try Data(contentsOf:generated),successfulMediaUploads:true)
        let id = try request.stableID()
        let durable = root.appendingPathComponent("jobs/"+id)
        let media = volume.appendingPathComponent("jobs/"+id)
        try await StorageManager.$testMediaWorkspace.withValue(volume) {
            try await Coordinator.$deliveryOverride.withValue(provider) {
                let result = try await Coordinator(root:root).run(request) {job in
                    guard job.state == .qaPassed,job.stage == "local package" else {return}
                    XCTAssertEqual(job.source?.path,media.appendingPathComponent("original.mp4").path)
                    let clip = try XCTUnwrap(job.clips.first)
                    XCTAssertEqual(try Integrity.sha256(media.appendingPathComponent(clip.filename)),clip.sha256)
                    for name in ["original.mp4",clip.filename,"transcript.json","scratch"] {
                        XCTAssertFalse(FileManager.default.fileExists(atPath:durable.appendingPathComponent(name).path),name)
                        XCTAssertTrue(FileManager.default.fileExists(atPath:media.appendingPathComponent(name).path),name)
                    }
                    XCTAssertTrue(FileManager.default.fileExists(atPath:durable.appendingPathComponent("evidence/1/qa.json").path))
                }
                XCTAssertEqual(result.state,.completed,result.error ?? "")
                let clip = try XCTUnwrap(result.clips.first)
                XCTAssertFalse(FileManager.default.fileExists(atPath:media.appendingPathComponent("original.mp4").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath:media.appendingPathComponent(clip.filename).path))
                XCTAssertTrue(FileManager.default.fileExists(atPath:media.appendingPathComponent("transcript.json").path))
                XCTAssertTrue(FileManager.default.fileExists(atPath:durable.appendingPathComponent("clip_manifest.json").path))
                XCTAssertTrue(FileManager.default.fileExists(atPath:durable.appendingPathComponent("job.json").path))
                let calls = await provider.calls
                let reopened = try await Coordinator(root:root).run(request)
                XCTAssertEqual(reopened.state,.completed,reopened.error ?? "")
                XCTAssertEqual(reopened.clips.first?.drive?.id,clip.drive?.id)
                let afterReopen = await provider.calls
                XCTAssertEqual(afterReopen,calls)
            }
        }
    }

    func testSSDDisconnectAfterFinalReadbackPreservesCompletedWithoutDeletionAuthority() async throws {
        let root = try workspace(), volume = try workspace()
        defer {
            try? FileManager.default.removeItem(at:root)
            try? FileManager.default.removeItem(at:volume)
        }
        var request = try Fixtures.request(dir:root,path:"unused")
        request.fileToDrive = true
        var (job,durable) = try completed(request,root:root)
        job.state = .qaPassed
        job.clips[0].drive = nil
        job.companions = [:]
        job.registerRows = []
        let checkpoint = durable.appendingPathComponent("job.json")
        try Persistence.save(job,to:checkpoint)
        let media = volume.appendingPathComponent("jobs/"+job.id)
        let offline = volume.appendingPathComponent("disconnected-job")
        let name = job.clips[0].filename
        try FileManager.default.createDirectory(at:media,withIntermediateDirectories:true)
        try FileManager.default.moveItem(at:durable.appendingPathComponent(name),to:media.appendingPathComponent(name))
        let provider = RecoveryDelivery(successfulMediaUploads:true,afterPackageReadback:{
            try FileManager.default.moveItem(at:media,to:offline)
        })
        try await StorageManager.$testMediaWorkspace.withValue(volume) {
            try await Coordinator.$deliveryOverride.withValue(provider) {
                let result = try await Coordinator(root:root).run(request)
                XCTAssertEqual(result.state,.completed,result.error ?? "")
                let stored: JobRecord = try Persistence.load(checkpoint)
                XCTAssertEqual(stored.state,.completed)
                XCTAssertTrue(stored.hasRequiredCompletionEvidence)
                XCTAssertNil(stored.postDeliveryMediaCleanup)
                XCTAssertTrue(stored.storageWarnings?.contains(where:{$0.contains("Local media retained")}) == true)
                let calls = await provider.calls
                try FileManager.default.moveItem(at:offline,to:media)
                let reopened = try await Coordinator(root:root).run(request)
                XCTAssertEqual(reopened.state,.completed)
                XCTAssertNil(reopened.postDeliveryMediaCleanup)
                XCTAssertEqual(try Integrity.sha256(media.appendingPathComponent(name)),stored.clips[0].sha256)
                let reopenedCalls = await provider.calls
                XCTAssertEqual(reopenedCalls,calls)
            }
        }
    }

    func testSplitWorkspaceResumesLegacyOriginalAndAcceptedClipWithoutRedownloading() async throws {
        let root = try workspace(), volume = try workspace()
        defer {
            try? FileManager.default.removeItem(at:root)
            try? FileManager.default.removeItem(at:volume)
        }
        var request = try Fixtures.request(dir:root,path:"unused")
        request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed
        saved.clips[0].drive = nil
        saved.companions = [:]
        saved.registerRows = []
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery(filingFault:"package-verify",successfulMediaUploads:true)
        let result = try await StorageManager.$testMediaWorkspace.withValue(volume) {
            try await Coordinator.$deliveryOverride.withValue(provider) {
                try await Coordinator(root:root).run(request) {job in
                    XCTAssertFalse(job.stage.hasPrefix("render clip"),"Legacy accepted media must be reused")
                }
            }
        }
        XCTAssertEqual(result.error,"Synthetic package verification failure")
        XCTAssertEqual(result.state,.qaPassed)
        XCTAssertNil(result.postDeliveryMediaCleanup)
        XCTAssertEqual(result.source?.path,saved.source?.path)
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
        let downloads = await provider.downloads
        XCTAssertEqual(downloads,0)
    }

    func testVerifiedDeliveryEvictsLocalClipAndReopensWithoutProviderWork() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let clip = directory.appendingPathComponent(saved.clips[0].filename)
        let source = URL(fileURLWithPath:saved.source!.path)
        let provider = RecoveryDelivery(successfulMediaUploads:true)
        let coordinator = try Coordinator(root:root)

        let completed = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await coordinator.run(request)
        }
        XCTAssertEqual(completed.state,.completed,completed.error ?? "")
        XCTAssertTrue(completed.hasRequiredCompletionEvidence)
        XCTAssertFalse(FileManager.default.fileExists(atPath:clip.path),"Verified local clip is redundant after complete Drive/readback/record delivery")
        XCTAssertTrue(FileManager.default.fileExists(atPath:source.path),"User-selected original input must remain")
        XCTAssertTrue(FileManager.default.fileExists(atPath:directory.appendingPathComponent("transcript.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:directory.appendingPathComponent("clip_manifest.json").path))
        XCTAssertTrue(Records.archiveReceiptMatchesSource(try XCTUnwrap(completed.source)))
        let cleanup = try XCTUnwrap(completed.postDeliveryMediaCleanup)
        XCTAssertEqual(cleanup.removedBytes,saved.clips[0].bytes)
        let freeChange = try XCTUnwrap(cleanup.freeBytesAfter)-XCTUnwrap(cleanup.freeBytesBefore)
        print("POST_DELIVERY_FIXTURE logicalBytesRemoved=\(cleanup.removedBytes) measuredFreeSpaceChange=\(freeChange)")
        let calls = await provider.calls

        let reopened = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await coordinator.run(request)
        }
        XCTAssertEqual(reopened.state,.completed)
        XCTAssertEqual(reopened.clips[0].drive?.url,completed.clips[0].drive?.url)
        XCTAssertEqual(JobPresentation(job:reopened,runtimeRoot:root).localPlaybackMessage,
                       "Local playback unavailable for 1 of 1 clips; verified Drive copies remain available.")
        let reopenedCalls = await provider.calls
        XCTAssertEqual(reopenedCalls,calls,"Completed reopen must not repeat provider work")
    }

    func testSameSourceReuseCopiesSelectedInputOrRestoresEvictedOwnedCopy() async throws {
        for copyExisting in [false,true] {
            for evicted in [false,true] {
                let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
                var request = try Fixtures.request(dir:root,path:"unused")
                if !copyExisting {
                    request.localPath = nil
                    request.sourceID = "x:broadcast:synthetic"
                    request.originalURL = "https://x.com/i/broadcasts/synthetic"
                }
                let (saved,_) = try completed(request,root:root)
                let prior = try XCTUnwrap(saved.source)
                let sourceBytes = try Data(contentsOf:URL(fileURLWithPath:prior.path))
                if evicted {try FileManager.default.removeItem(atPath:prior.path)}
                let nextDirectory = root.appendingPathComponent("jobs/next-source-job",isDirectory:true)
                try FileManager.default.createDirectory(at:nextDirectory,withIntermediateDirectories:true)
                let downloads = ReusableSourceDownloadCounter()
                let restored = try await Coordinator.materializeReusableSource(prior,directory:nextDirectory,
                    expectedSHA256:prior.sha256,archiveFallback:nil,copyExisting:copyExisting) {reference,directory in
                        await downloads.increment()
                        XCTAssertEqual(reference,prior.archiveReference)
                        let local = directory.appendingPathComponent("original.mp4")
                        try sourceBytes.write(to:local)
                        return local
                    }
                let downloadCount = await downloads.count
                let materializedIntoCurrentJob = copyExisting || evicted
                XCTAssertEqual(try Integrity.sha256(restored),prior.sha256)
                XCTAssertEqual(restored.path,materializedIntoCurrentJob
                    ? nextDirectory.appendingPathComponent("original.mp4").path : prior.path)
                XCTAssertEqual(downloadCount,evicted ? 1:0)
                XCTAssertEqual(FileManager.default.fileExists(atPath:prior.path),!evicted,
                               "Materialization must preserve the prior job's source bytes")
            }
        }
    }

    func testEvictedSameSourceWithoutVerifiedArchiveFailsClosed() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let (saved,_) = try completed(request,root:root)
        var prior = try XCTUnwrap(saved.source)
        try FileManager.default.removeItem(atPath:prior.path)
        prior.archiveReceipt = nil;prior.archiveReference = nil
        let nextDirectory = root.appendingPathComponent("jobs/next-source-job",isDirectory:true)
        try FileManager.default.createDirectory(at:nextDirectory,withIntermediateDirectories:true)
        do {
            _ = try await Coordinator.materializeReusableSource(prior,directory:nextDirectory,
                expectedSHA256:prior.sha256,archiveFallback:nil) {_,_ in
                    XCTFail("No archive authority means no download")
                    throw JoeyError.failed("Unexpected source download")
                }
            XCTFail("Evicted source without an archive receipt must remain blocked")
        } catch {XCTAssertTrue(error.localizedDescription.contains("no hash-bound Drive archive"))}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at:nextDirectory,includingPropertiesForKeys:nil).isEmpty)
    }

    func testResumingExistingJobWithMissingLocalOriginalRestoresFromVerifiedArchive() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.localPath = nil
        request.sourceID = "youtube:synthetic-ep979"
        request.originalURL = "https://www.youtube.com/watch?v=synthetic979"
        request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        let sourceURL = URL(fileURLWithPath:saved.source!.path)
        let sourceBytes = try Data(contentsOf:sourceURL)
        try FileManager.default.removeItem(at:sourceURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath:sourceURL.path))
        saved.state = .qaPassed;saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))

        let provider = RecoveryDelivery(archivedSourceBytes:sourceBytes,successfulMediaUploads:true)
        let coordinator = try Coordinator(root:root)
        let resumed = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await coordinator.run(request)
        }
        XCTAssertEqual(resumed.state,.completed,resumed.error ?? "")
        let downloads = await provider.downloads
        XCTAssertEqual(downloads,1,"Missing local original on an existing job must restore once from its verified Drive archive")
        XCTAssertEqual(resumed.source?.sha256,saved.source?.sha256)
    }

    func testIncompleteDrivePackagePreservesLocalMedia() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let clip = directory.appendingPathComponent(saved.clips[0].filename)
        let source = URL(fileURLWithPath:saved.source!.path)
        let provider = RecoveryDelivery(filingFault:"package-verify",successfulMediaUploads:true)

        let result = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request)
        }
        XCTAssertNotEqual(result.state,.completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath:clip.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:source.path))
    }

    func testInterruptedPostDeliveryCleanupResumesOnlyRemainingFiles() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.localPath = nil
        request.sourceID = "x:broadcast:synthetic"
        request.originalURL = "https://x.com/i/broadcasts/synthetic"
        request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let clip = directory.appendingPathComponent(saved.clips[0].filename)
        let source = URL(fileURLWithPath:saved.source!.path)
        let provider = RecoveryDelivery(successfulMediaUploads:true)
        let coordinator = try Coordinator(root:root)

        let interrupted = try await StorageManager.$testMediaEvictionStopAfterUnlink.withValue(1) {
            try await Coordinator.$deliveryOverride.withValue(provider) {
                try await coordinator.run(request)
            }
        }
        XCTAssertEqual(interrupted.state,.completed,interrupted.error ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath:source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:clip.path),"Second eligible file must remain after simulated interruption")
        let calls = await provider.calls

        let reopened = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await coordinator.run(request)
        }
        XCTAssertEqual(reopened.state,.completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath:clip.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:source.path))
        XCTAssertTrue(reopened.postDeliveryMediaCleanup?.files.contains(where:{$0.outcome == .absent}) == true,
                      "An unlink before its receipt update must reconcile as already absent")
        let reopenedCalls = await provider.calls
        XCTAssertEqual(reopenedCalls,calls,"Cleanup resume and completed reopen must not contact providers")
        XCTAssertTrue(FileManager.default.fileExists(atPath:directory.appendingPathComponent("transcript.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:directory.appendingPathComponent("clip_manifest.json").path))
    }

    func testChangedLocalIdentityAndOtherJobDependencyRetainMedia() throws {
        for dependency in [false,true] {
            let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
            let request = try Fixtures.request(dir:root,path:"unused")
            var (saved,directory) = try completed(request,root:root)
            let archive = try syntheticArchiveReceipt(source:saved.source!,request:request)
            saved.source!.archiveReference = archive.url;saved.source!.archiveReceipt = archive
            let clip = directory.appendingPathComponent(saved.clips[0].filename)
            if dependency {
                var dependentRequest = try Fixtures.request(dir:root,path:clip.path)
                dependentRequest.sourceID = "dependent-source"
                var other = JobRecord(id:"dependent-job",request:dependentRequest)
                other.state = .processing
                try Persistence.save(other,to:root.appendingPathComponent("jobs/dependent-job/job.json"))
            }
            let lock = try ProcessingLock(directory:root)
            let storage = try StorageManager(root:root,lock:lock)
            saved.postDeliveryMediaCleanup = try storage.preparePostDeliveryMediaCleanup(job:saved,directory:directory)
            let checkpoint = directory.appendingPathComponent("job.json")
            try Persistence.save(saved,to:checkpoint)
            if !dependency {try Data("Replaced local bytes".utf8).write(to:clip)}
            try storage.resumePostDeliveryMediaCleanup(job:&saved,checkpoint:checkpoint)
            XCTAssertTrue(FileManager.default.fileExists(atPath:clip.path))
            let item = try XCTUnwrap(saved.postDeliveryMediaCleanup?.files.first(where:{$0.role == .acceptedClip}))
            XCTAssertEqual(item.outcome,.retained)
            XCTAssertTrue(item.reason.contains(dependency ? "Referenced by another saved job" : "Local file inode"))
        }
    }

    func testHistoricalCompletedJobWithoutCleanupIntentIsNotSwept() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let (saved,directory) = try completed(request,root:root)
        let checkpoint = directory.appendingPathComponent("job.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:checkpoint)) as? [String:Any])
        object.removeValue(forKey:"postDeliveryMediaCleanup")
        if var source = object["source"] as? [String:Any] {
            source.removeValue(forKey:"archiveReceipt");object["source"] = source
        }
        try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]).write(to:checkpoint)
        let clip = directory.appendingPathComponent(saved.clips[0].filename)

        let reopened = try await Coordinator(root:root).run(request)
        XCTAssertEqual(reopened.state,.completed)
        XCTAssertNil(reopened.postDeliveryMediaCleanup)
        XCTAssertTrue(FileManager.default.fileExists(atPath:clip.path),"Historical completed jobs are never swept merely because the app reopened")
    }

    func testMissingTaxstoneRegisterRecoveryDoesNotRerenderOrRetranscribe() async throws {
        let root = try workspace(), volume = try workspace()
        defer {
            try? FileManager.default.removeItem(at:root)
            try? FileManager.default.removeItem(at:volume)
        }
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.source!.archiveReceipt = nil // Legacy job predates the receipt-bound cleanup contract.
        saved.taxstoneRegisterEvidence = nil
        let acceptedHash = try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename))
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery()
        let media = volume.appendingPathComponent("jobs/"+saved.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath:media.path))
        let result = try await StorageManager.$testMediaWorkspace.withValue(volume) {
            try await Coordinator.$deliveryOverride.withValue(provider) {
                try await Coordinator(root:root).run(request) {job in
                    XCTAssertFalse(job.stage.hasPrefix("render clip"),"Register-only recovery must not rerender accepted media")
                    XCTAssertFalse(job.stage == "transcription","Register-only recovery must not retranscribe accepted source")
                    if job.stage == "register reconciliation" {
                        XCTAssertTrue(FileManager.default.fileExists(atPath:media.appendingPathComponent("tmp").path))
                        XCTAssertEqual(try Persistence.activeTemporaryDirectory().path,media.appendingPathComponent("tmp").path)
                    }
                }
            }
        }
        XCTAssertEqual(result.state,.completed,result.error ?? "")
        XCTAssertTrue(result.hasRequiredCompletionEvidence)
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),acceptedHash)
        XCTAssertNil(result.postDeliveryMediaCleanup,"Register-only recovery must not sweep a historical completed package")
        let downloads = await provider.downloads
        let artworkCalls = await provider.artworkCalls
        let clipCreations = await provider.clipCreations
        let clipAttempts = await provider.clipAttempts
        XCTAssertEqual(downloads,0)
        XCTAssertEqual(artworkCalls,0)
        XCTAssertEqual(clipCreations,0)
        XCTAssertEqual(clipAttempts,0)
        XCTAssertNotNil(result.taxstoneRegisterEvidence)
    }

    func testTaxstoneRegisterRecoveryWithoutArchiveIdentityStopsBeforeRegisterWork() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.source!.archiveReference = nil;saved.source!.archiveReceipt = nil
        saved.taxstoneRegisterEvidence = nil
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery()

        let result = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request)
        }

        XCTAssertNotEqual(result.state,.completed)
        XCTAssertTrue(result.error?.contains("Existing Taxstone archive identity is missing") == true,result.error ?? "")
        XCTAssertTrue(result.completionReconciliationRequired == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath:directory.appendingPathComponent(saved.clips[0].filename).path))
        let calls = await provider.calls
        XCTAssertEqual(calls,0,"No register work may run without a stable source archive identity")
    }

    func testTaxstoneRegisterRecoveryRequiresFinalPackageVerificationAndPersistsRoute() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.taxstoneRegisterEvidence = nil
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))

        let failedProvider = RecoveryDelivery(filingFault:"package-verify")
        let failed = try await Coordinator.$deliveryOverride.withValue(failedProvider) {
            try await Coordinator(root:root).run(request)
        }
        XCTAssertNotEqual(failed.state,.completed)
        XCTAssertTrue(failed.completionReconciliationRequired == true)
        let checkpoint: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
        XCTAssertTrue(checkpoint.completionReconciliationRequired == true)

        let recoveredProvider = RecoveryDelivery()
        let recovered = try await Coordinator.$deliveryOverride.withValue(recoveredProvider) {
            try await Coordinator(root:root).run(request) {job in
                XCTAssertFalse(job.stage.hasPrefix("render clip"),"Register-only retry must not rerender accepted media")
                XCTAssertFalse(job.stage == "transcription","Register-only retry must not retranscribe accepted source")
            }
        }
        XCTAssertEqual(recovered.state,.completed,recovered.error ?? "")
        XCTAssertNil(recovered.completionReconciliationRequired)
        XCTAssertTrue(recovered.hasRequiredCompletionEvidence)
    }

    func testTaxstoneManifestValidationFailureRemainsBlockedAcrossRetries() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone; request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.taxstoneRegisterEvidence = nil
        var conflicting = saved
        conflicting.clips[0].title = "Conflicting manifest"
        _ = try Records.write(job:conflicting,directory:directory)
        let manifest = directory.appendingPathComponent("clip_manifest.json")
        var receipt = try XCTUnwrap(saved.companions[manifest.lastPathComponent])
        receipt.bytes = Int64(try Data(contentsOf:manifest).count)
        receipt.md5 = try Integrity.md5(manifest)
        receipt.sha256 = try Integrity.sha256(manifest)
        saved.companions[manifest.lastPathComponent] = receipt
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let preservedManifestBytes = try Data(contentsOf:manifest)
        let provider = RecoveryDelivery()

        for _ in 0..<2 {
            let result = try await Coordinator.$deliveryOverride.withValue(provider) {
                try await Coordinator(root:root).run(request)
            }
            XCTAssertNotEqual(result.state,.completed)
            XCTAssertTrue(result.completionReconciliationRequired == true)
            XCTAssertNil(result.completionManifestValidated)
            XCTAssertTrue(result.error?.contains("Saved manifest disagrees") == true,result.error ?? "")
            XCTAssertEqual(try Data(contentsOf:manifest),preservedManifestBytes,
                "A rejected manifest must remain byte-identical across recovery retries")
            let calls = await provider.calls
            XCTAssertEqual(calls,0)
        }
    }

    func testInterruptedTaxstoneFinalCompanionRecoveryRetriesWithoutProcessing() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed
        saved.stage = "final Drive package verification"
        saved.completionReconciliationRequired = true
        saved.taxstoneRegisterEvidence = nil
        let generated = try Records.write(job:saved,directory:directory)
        for file in generated {
            var receipt = try XCTUnwrap(saved.companions[file.lastPathComponent])
            receipt.bytes = Int64(try Data(contentsOf:file).count)
            receipt.md5 = try Integrity.md5(file)
            receipt.sha256 = try Integrity.sha256(file)
            saved.companions[file.lastPathComponent] = receipt
        }
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let acceptedHash = try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename))
        let failedName = "clip_manifest.json"
        let provider = RecoveryDelivery(companionFailureName:failedName,companionFailureAfterCommit:true)
        await provider.seed(try XCTUnwrap(saved.clips[0].drive))
        for receipt in saved.companions.values {await provider.seed(receipt)}
        let progress: @Sendable (JobRecord) async throws -> Void = {job in
            XCTAssertFalse(job.stage.hasPrefix("render clip"),"Pending final-companion recovery must not rerender accepted media")
            XCTAssertFalse(job.stage == "transcription","Pending final-companion recovery must not retranscribe accepted source")
        }
        let interrupted = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request,progress:progress)
        }
        XCTAssertEqual(interrupted.state,.qaPassed)
        XCTAssertTrue(interrupted.completionReconciliationRequired == true)
        XCTAssertNotNil(interrupted.companions[failedName])
        XCTAssertNotEqual(interrupted.companions[failedName]?.sha256,
                          try Integrity.sha256(directory.appendingPathComponent(failedName)))
        XCTAssertNotNil(interrupted.companions["RECONCILE.md"])

        let recovered = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request,progress:progress)
        }
        XCTAssertEqual(recovered.state,.completed,recovered.error ?? "")
        XCTAssertNil(recovered.completionReconciliationRequired)
        XCTAssertTrue(recovered.hasRequiredCompletionEvidence)
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),acceptedHash)
        let clipCreations = await provider.clipCreations
        let clipAttempts = await provider.clipAttempts
        let downloads = await provider.downloads
        let artworkCalls = await provider.artworkCalls
        XCTAssertEqual(clipCreations,0)
        XCTAssertEqual(clipAttempts,0)
        XCTAssertEqual(downloads,0)
        XCTAssertEqual(artworkCalls,0)
    }

    func testAcceptedClipsWithoutCompanionReceiptsRecoverInterruptedCompanionsAndReopenSafely() async throws {
        for companionIndex in 0..<4 {
            for afterCommit in [false,true] {
                let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
                var request = try Fixtures.request(dir:root,path:"unused");request.owner = .taxstone;request.fileToDrive = true
                var (saved,directory) = try completed(request,root:root)
                saved.state = .qaPassed;saved.stage = "companion records";saved.companions = [:]
                try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
                let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
                let acceptedReceipt = try XCTUnwrap(persisted.clips[0].drive)
                let output = directory.appendingPathComponent(saved.clips[0].filename)
                let original = URL(fileURLWithPath:saved.source!.path)
                let names = Records.companionNames(source:saved.source!)
                let failedName = names[companionIndex]
                let provider = RecoveryDelivery(companionFailureName:failedName,companionFailureAfterCommit:afterCommit)
                await provider.seed(acceptedReceipt)
                let checkStages: @Sendable (JobRecord) async throws -> Void = {job in
                    if job.stage.hasPrefix("render clip") || job.stage.hasPrefix("QA clip") {
                        throw JoeyError.failed("Companion recovery must preserve accepted clips without rendering or QA")
                    }
                    if job.stage == "companion records",job.error == nil {XCTAssertEqual(job.state,.filed)}
                }
                let interrupted = try await Coordinator.$deliveryOverride.withValue(provider) {
                    try await Coordinator(root:root).run(request,progress:checkStages)
                }
                XCTAssertEqual(interrupted.state,.qaPassed)
                XCTAssertEqual(interrupted.error,"Synthetic interrupted companion: "+failedName)
                XCTAssertNil(interrupted.companions[failedName],"A lost response cannot fabricate a saved receipt")
                XCTAssertFalse(interrupted.hasRequiredCompletionEvidence)
                XCTAssertEqual(interrupted.clips,persisted.clips)
                let firstCommitted = await provider.committed
                XCTAssertEqual(firstCommitted[failedName] != nil,afterCommit)

                let recovered = try await Coordinator.$deliveryOverride.withValue(provider) {
                    try await Coordinator(root:root).run(request,progress:checkStages)
                }
                XCTAssertEqual(recovered.state,.completed,recovered.error ?? failedName)
                XCTAssertTrue(recovered.hasRequiredCompletionEvidence)
                XCTAssertEqual(recovered.id,persisted.id);XCTAssertEqual(recovered.folderID,persisted.folderID)
                XCTAssertEqual(recovered.clips,persisted.clips)
                XCTAssertEqual(Set(recovered.companions.keys),Set(names))
                let committed = await provider.committed
                for name in names {
                    let receipt = try XCTUnwrap(recovered.companions[name])
                    XCTAssertEqual(receipt,committed[name])
                    XCTAssertEqual(receipt.sha256,try Integrity.sha256(directory.appendingPathComponent(name)))
                    XCTAssertEqual(receipt.parent,recovered.folderID)
                }
                if afterCommit {XCTAssertEqual(recovered.companions[failedName]?.id,firstCommitted[failedName]?.id)}
                let creations = await provider.clipCreations, attempts = await provider.clipAttempts
                let companionCreations = await provider.companionCreations
                XCTAssertEqual(creations,0,"Existing accepted media cannot be uploaded again to recover companions")
                XCTAssertEqual(attempts,2,"Each retry reconciles the accepted provider object")
                XCTAssertEqual(companionCreations,Dictionary(uniqueKeysWithValues:names.map {($0,1)}))
                XCTAssertEqual(Set(committed.values.map(\.id)).count,5,"Exactly one clip and four canonical companions")
                let calls = await provider.calls
                let finalCheckpoint: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
                let recordBytes = try Dictionary(uniqueKeysWithValues:names.map {($0,try Data(contentsOf:directory.appendingPathComponent($0)))})
                for _ in 0..<2 {
                    let reopened = try await Coordinator.$deliveryOverride.withValue(provider) {
                        try await Coordinator(root:root).run(request,progress:checkStages)
                    }
                    XCTAssertEqual(reopened.state,.completed);XCTAssertEqual(reopened.companions,finalCheckpoint.companions)
                    XCTAssertEqual(reopened.clips,persisted.clips)
                    for (name,bytes) in recordBytes {XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent(name)),bytes)}
                }
                let finalCalls = await provider.calls;XCTAssertEqual(finalCalls,calls,"Completed reopen cannot repeat provider work")
                XCTAssertFalse(FileManager.default.fileExists(atPath:output.path),"Newly completed delivery evicts its Joey-owned accepted clip")
                XCTAssertEqual(try Integrity.sha256(original),persisted.source?.sha256)
                XCTAssertEqual(recovered.clips[0].sha256,persisted.clips[0].sha256)
                XCTAssertEqual(recovered.clips[0].drive?.sha256,persisted.clips[0].sha256)
            }
        }
    }

    func testTaxstonePreplanningCheckpointsRetainOriginalJobIdentity() throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone;request.sourceID = "soundcloud:123";request.localPath = nil
        request.originalURL = "https://drive.google.com/file/d/synthetic_archive_123456789/view"
        request.archiveReference = request.originalURL;request.productionWorkflow = .taxstoneLibrary;request.fileToDrive = true
        request.expectedSourceSHA256 = String(repeating:"a",count:64)
        for stage in ["source","original archive verification","transcription","planning"] {
            var job = JobRecord(id:"existing-taxstone-job",request:request)
            job.state = .processing;job.stage = stage
            if stage != "source" {job.source = source(request)}
            if stage == "planning" {
                job.transcript = Transcript(sourceID:request.sourceID,sourceSHA256:request.expectedSourceSHA256!,duration:100,
                    engine:"fixture",segments:[TranscriptSegment(start:0,end:100,text:"Synthetic complete transcript.")])
            }
            var episode = TaxstoneLibraryEpisode(id:request.sourceID,title:"Fixture",driveID:"synthetic_archive_123456789",sourceSHA256:request.expectedSourceSHA256!)
            XCTAssertNoThrow(try TaxstoneLibrary.reconcile(&episode,job:job,directory:root),stage)
            XCTAssertEqual(episode.jobID,job.id,stage)
            XCTAssertEqual(episode.status,"RESUMABLE",stage)
            XCTAssertEqual(episode.plannedClips,0)
        }
    }
    func testTaxstoneCoordinatorResumesEveryPreplanningStageInTheSameDirectory() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let original = root.appendingPathComponent("source.mp4")
        _ = try await Processes.run("ffmpeg",["-v","error","-f","lavfi","-i","testsrc2=s=320x180:r=30:d=2",
            "-c:v","libx264","-pix_fmt","yuv420p",original.path])
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone;request.sourceID = "soundcloud:synthetic-123";request.localPath = nil
        request.originalURL = "https://drive.google.com/file/d/synthetic_archive_123456789/view"
        request.archiveReference = request.originalURL;request.productionWorkflow = .taxstoneLibrary;request.fileToDrive = true
        request.expectedSourceSHA256 = try Integrity.sha256(original)
        let inspected = try await Media.inspect(original,request:request)
        let transcript = Transcript(sourceID:request.sourceID,sourceSHA256:inspected.sha256,duration:inspected.duration,
            engine:"Synthetic cached transcript",segments:[TranscriptSegment(start:0,end:inspected.duration,text:"Complete synthetic source.")])
        for stage in ["source","original archive verification","transcription","planning"] {
            let runtime = root.appendingPathComponent(stage.replacingOccurrences(of:" ",with:"-"))
            var job = JobRecord(id:try legacyID(request),request:request)
            job.state = .processing;job.stage = stage
            if stage != "source" {job.source = inspected}
            if stage == "planning" {job.transcript = transcript}
            let directory = runtime.appendingPathComponent("jobs/"+job.id)
            try Persistence.save(job,to:directory.appendingPathComponent("job.json"))
            // A previously imported valid cache is independent of the durable
            // coordinator stage. No ASR helper or real historical data is read.
            try Persistence.save(transcript,to:directory.appendingPathComponent("transcript.json"))
            let provider = RecoveryDelivery(original:original)
            let coordinator = try Coordinator(root:runtime)
            let resumed = try await Coordinator.$deliveryOverride.withValue(provider) {
                try await coordinator.run(request) {progress in
                    if progress.state == .processing,progress.stage == "planning",!progress.clips.isEmpty {throw CancellationError()}
                }
            }
            XCTAssertEqual(resumed.id,job.id,stage);XCTAssertEqual(resumed.state,.cancelled,resumed.error ?? stage)
            XCTAssertEqual(resumed.planningBasis,.transcriptAssisted,stage)
            XCTAssertEqual(resumed.clips.count,1,stage)
            XCTAssertEqual(resumed.source?.sha256,inspected.sha256,stage)
            XCTAssertEqual(resumed.transcript,transcript,stage)
            let jobs = try await coordinator.jobs(),downloads = await provider.downloads
            XCTAssertEqual(jobs.count,1);XCTAssertEqual(downloads,stage == "source" ? 1 : 0)
            XCTAssertEqual(try Integrity.sha256(original),inspected.sha256)
        }
    }
    func testCompletedCheckpointReopensAfterCapabilityExpiryWithoutChangingAcceptedBytes() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.fileToDrive = true
        request.profile.x!.checkedAt = Date().addingTimeInterval(-7200)
        request.profile.instagram!.checkedAt = Date().addingTimeInterval(-7200)
        request.profile.x!.validUntil = Date().addingTimeInterval(-3600)
        request.profile.instagram!.validUntil = Date().addingTimeInterval(-3600)
        let (saved,directory) = try completed(request,root:root)
        let checkpoint = directory.appendingPathComponent("job.json")
        let original = try Data(contentsOf:checkpoint)
        let result = try await Coordinator(root:root).run(request)
        XCTAssertEqual(result.id,saved.id)
        XCTAssertEqual(result.state,.completed)
        XCTAssertEqual(try Data(contentsOf:checkpoint),original)
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
    }
    func testCompletedCheckpointRejectsDriveReceiptForDifferentAcceptedBytes() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused");request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.clips[0].drive!.sha256 = String(repeating:"b",count:64)
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
        let result = try await Coordinator(root:root).run(request)
        XCTAssertEqual(result.state,.qaPassed)
        XCTAssertTrue(result.error?.contains("Completed checkpoint lacks required delivery evidence") == true)
        XCTAssertFalse(JobPresentation(job:result).completed)
        XCTAssertEqual(result.clips[0].drive,persisted.clips[0].drive,"Preserve conflicting evidence for reconciliation")
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
    }
    func testRenewedRequestFindsLegacyCheckpointInsteadOfCreatingSecondJob() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let (saved,directory) = try completed(request,root:root)
        let renewed = try renew(request,in:root)
        XCTAssertEqual(try request.stableID(),try renewed.stableID())
        let coordinator = try Coordinator(root:root)
        let result = try await coordinator.run(renewed) {job in
            if job.stage == "source",job.state == .processing {throw CancellationError()}
        }
        XCTAssertEqual(result.id,saved.id)
        XCTAssertEqual(result.state,.completed)
        XCTAssertEqual(result.request.profile.x?.accountEvidence.sha256,renewed.profile.x?.accountEvidence.sha256)
        let jobs = try await coordinator.jobs()
        XCTAssertEqual(jobs.count,1)
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
    }
    func testRenewedOwnerSettingsReachPartialFiledAndCompletedJobs() async throws {
        for state in [JobState.processing,.filed,.completed] {
            let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
            var request = try Fixtures.request(dir:root,path:"unused")
            request.owner = .taxstone
            var (saved,directory) = try completed(request,root:root)
            saved.state = state
            try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
            var settings = Configuration();settings.taxstoneProfile = try renew(request,in:root).profile
            try Persistence.save(settings,to:root.appendingPathComponent("settings.json"))
            let result = try await Coordinator(root:root).run(request) {job in
                if job.stage == "source",job.state == .processing {throw CancellationError()}
            }
            XCTAssertEqual(result.id,saved.id)
            XCTAssertEqual(result.request.profile.x?.accountEvidence.sha256,settings.taxstoneProfile?.x?.accountEvidence.sha256)
            XCTAssertEqual(result.clips.map(\.sha256),saved.clips.map(\.sha256))
            XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
        }
    }
    func testCapabilityRenewalRejectsChangedAccountSurfaceAndTechnicalContract() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let (saved,directory) = try completed(request,root:root)
        let before = try Data(contentsOf:directory.appendingPathComponent("job.json"))
        let renewed = try renew(request,in:root)
        var changed: [JobRequest] = []
        var next = renewed;next.profile.x!.account = "different-account";changed.append(next)
        next = renewed;next.profile.instagram!.surface = "different-upload-destination";changed.append(next)
        next = renewed;next.profile.x!.maxDuration -= 10;changed.append(next)
        next = renewed;next.profile.instagram!.maxBytes -= 1;changed.append(next)
        next = renewed;next.profile.width = 1080;next.profile.height = 1920;changed.append(next)
        let coordinator = try Coordinator(root:root)
        for proposed in changed {
            do {_ = try await coordinator.run(proposed);XCTFail("Incompatible resume accepted")}
            catch {XCTAssertTrue(error.localizedDescription.contains("saved account") || error.localizedDescription.contains("profile"),error.localizedDescription)}
            XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent("job.json")),before)
        }
        var settings = Configuration();settings.profile = changed[0].profile
        try Persistence.save(settings,to:root.appendingPathComponent("settings.json"))
        do {_ = try await coordinator.run(request);XCTFail("Incompatible configured renewal accepted")}
        catch {XCTAssertTrue(error.localizedDescription.contains("saved account"),error.localizedDescription)}
        XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent("job.json")),before)
        let jobs = try await coordinator.jobs()
        XCTAssertEqual(jobs.count,1);XCTAssertEqual(jobs.first?.id,saved.id)
    }
    func testCapabilityWideningRenewsObservationsWithoutChangingSavedContract() throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.owner = .taxstone
        request.profile.x!.maxWidth = 1080;request.profile.instagram!.maxWidth = 1080
        let identity = try request.identityData(), stableID = try request.stableID()
        var proposed = try renew(request,in:root).profile
        proposed.x!.maxWidth = 1920;proposed.instagram!.maxWidth = 1920
        proposed.x!.maxDuration += 10;proposed.instagram!.maxBytes += 1
        var settings = Configuration();settings.taxstoneProfile = proposed
        let renewed = try settings.renewingCapabilities(in:request)
        XCTAssertEqual(try renewed.identityData(),identity)
        XCTAssertEqual(try renewed.stableID(),stableID)
        XCTAssertEqual(renewed.profile.x!.maxWidth,request.profile.x!.maxWidth)
        XCTAssertEqual(renewed.profile.instagram!.maxBytes,request.profile.instagram!.maxBytes)
        XCTAssertEqual(renewed.profile.x!.accountEvidence,proposed.x!.accountEvidence)
        XCTAssertEqual(renewed.profile.instagram!.validUntil,proposed.instagram!.validUntil)
    }
    func testCapabilityRestrictionReportsExactRequirementWithoutDisclosingAccountOrSurface() throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let renewed = try renew(request,in:root)
        var proposed = renewed.profile
        proposed.x!.maxWidth -= 1
        XCTAssertThrowsError(try request.profile.renewingEvidence(from:proposed)) {error in
            XCTAssertTrue(error.localizedDescription.contains("maxWidth"),error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains(String(request.profile.x!.maxWidth)),error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("Production Setup"),error.localizedDescription)
        }
        for field in ["platform","account","surface"] {
            proposed = renewed.profile
            if field == "platform" {proposed.x!.platform = "DUMMY_SECRET_PLATFORM"}
            if field == "account" {proposed.x!.account = "DUMMY_SECRET_ACCOUNT"}
            if field == "surface" {proposed.x!.surface = "DUMMY_SECRET_SURFACE"}
            XCTAssertThrowsError(try request.profile.renewingEvidence(from:proposed)) {error in
                XCTAssertTrue(error.localizedDescription.contains(field),error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains("DUMMY_SECRET"),error.localizedDescription)
            }
        }
    }
    func testWiderConfiguredCapabilityResumesLegacyPartialCheckpointWithoutProviderWork() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused");request.owner = .taxstone
        request.profile.x!.maxWidth = 1080;request.profile.instagram!.maxWidth = 1080
        var (saved,directory) = try completed(request,root:root)
        saved.state = .failed;saved.error = "Previous capability verification failure"
        saved.clips[0].drive = nil;saved.companions = [:];saved.registerRows = []
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        var proposed = try renew(request,in:root).profile
        proposed.x!.maxWidth = 1920;proposed.instagram!.maxWidth = 1920
        var settings = Configuration();settings.taxstoneProfile = proposed
        try Persistence.save(settings,to:root.appendingPathComponent("settings.json"))
        let provider = RecoveryDelivery(), coordinator = try Coordinator(root:root)
        let result = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await coordinator.run(request) {job in
                if job.stage == "source",job.state == .processing {throw CancellationError()}
            }
        }
        XCTAssertEqual(result.id,saved.id)
        XCTAssertEqual(result.state,.cancelled)
        XCTAssertEqual(try result.request.identityData(),try request.identityData())
        XCTAssertEqual(result.clips.map(\.sha256),saved.clips.map(\.sha256))
        XCTAssertEqual(try Persistence.encoder.encode(result.clips.map(\.qa)),try Persistence.encoder.encode(saved.clips.map(\.qa)))
        XCTAssertEqual(try Integrity.sha256(directory.appendingPathComponent(saved.clips[0].filename)),saved.clips[0].sha256)
        let calls = await provider.calls, jobs = try await coordinator.jobs()
        XCTAssertEqual(calls,0);XCTAssertEqual(jobs.map(\.id),[saved.id])
    }
    func testResumeAssessmentRejectsEveryLowerLimitAndCanvasChange() throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let proposed = try renew(request,in:root).profile
        var variants: [(String,SharedProfile)] = []
        var next = proposed;next.x!.maxDuration -= 1;variants.append(("maxDuration",next))
        next = proposed;next.x!.maxBytes -= 1;variants.append(("maxBytes",next))
        next = proposed;next.x!.maxWidth -= 1;variants.append(("maxWidth",next))
        next = proposed;next.x!.maxHeight -= 1;variants.append(("maxHeight",next))
        next = proposed;next.instagram!.maxFPS -= 1;variants.append(("maxFPS",next))
        next = proposed;next.width = 1080;next.height = 1920;variants.append(("profile",next))
        for (field,profile) in variants {
            var settings = Configuration();settings.profile = profile
            let issue = try XCTUnwrap(settings.resumeIssue(for:request))
            XCTAssertTrue(issue.contains(field),issue)
            XCTAssertTrue(issue.contains("Production Setup"),issue)
        }
    }
    func testResumeAssessmentExplainsExpiredMissingAndChangedEvidenceWithoutFilePaths() throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let request = try Fixtures.request(dir:root,path:"unused")
        let proposed = try renew(request,in:root).profile
        var settings = Configuration();settings.profile = proposed
        XCTAssertNil(settings.resumeIssue(for:request,sourceKind:.nativeVideo))
        for platform in ["X","Instagram"] {
            var expired = proposed
            if platform == "X" {
                expired.x!.checkedAt = Date().addingTimeInterval(-7200)
                expired.x!.validUntil = Date().addingTimeInterval(-3600)
            } else {
                expired.instagram!.checkedAt = Date().addingTimeInterval(-7200)
                expired.instagram!.validUntil = Date().addingTimeInterval(-3600)
            }
            // The configured observation must be at least as recent as the saved
            // one, so an expired saved contract cannot fall back to fresh data.
            var saved = request
            saved.profile = expired
            settings.profile = expired
            let issue = try XCTUnwrap(settings.resumeIssue(for:saved))
            XCTAssertTrue(issue.contains(platform),issue)
            XCTAssertTrue(issue.contains("expired at"),issue)
            XCTAssertTrue(issue.contains("Production Setup"),issue)
        }
        var missing = proposed
        missing.x!.accountEvidence.path = root.appendingPathComponent("DUMMY_SECRET_MISSING_PROOF").path
        settings.profile = missing
        var issue = try XCTUnwrap(settings.resumeIssue(for:request))
        XCTAssertTrue(issue.contains("X account evidence file is missing"),issue)
        XCTAssertFalse(issue.contains("DUMMY_SECRET"),issue)
        var changed = proposed
        changed.x!.accountEvidence.sha256 = String(repeating:"0",count:64)
        settings.profile = changed
        issue = try XCTUnwrap(settings.resumeIssue(for:request))
        XCTAssertTrue(issue.contains("X account evidence SHA-256 changed"),issue)
        XCTAssertFalse(issue.contains(root.path),issue)
        let before = try Persistence.encoder.encode(settings)
        _ = settings.resumeIssue(for:request)
        XCTAssertEqual(try Persistence.encoder.encode(settings),before)
        XCTAssertNil(Configuration().resumeIssue(for:request),"Valid saved evidence can be used when no replacement profile is configured")
        var unsupported = request
        unsupported.profile.x!.maxWidth = 1080;unsupported.profile.instagram!.maxWidth = 1080
        XCTAssertTrue(Configuration().resumeIssue(for:unsupported,sourceKind:.nativeVideo)?.contains("1920×1080") == true)
    }
    func testFreshEvidenceStillRequiredBeforeIncompleteJobCanReachProvider() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused");request.fileToDrive = true
        request.profile.x!.checkedAt = Date().addingTimeInterval(-7200)
        request.profile.instagram!.checkedAt = Date().addingTimeInterval(-7200)
        request.profile.x!.validUntil = Date().addingTimeInterval(-3600)
        request.profile.instagram!.validUntil = Date().addingTimeInterval(-3600)
        var (saved,directory) = try completed(request,root:root)
        saved.state = .filed
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery()
        let blocked = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request)
        }
        XCTAssertEqual(blocked.id,saved.id);XCTAssertNotEqual(blocked.state,.completed)
        XCTAssertTrue(blocked.error?.contains("expired") == true)
        let calls = await provider.calls
        XCTAssertEqual(calls,0)
        XCTAssertEqual(blocked.clips.map(\.sha256),saved.clips.map(\.sha256))
    }
    func testExpiredCompletedEvidenceCannotHideChangedAcceptedOutput() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused")
        request.profile.x!.checkedAt = Date().addingTimeInterval(-7200)
        request.profile.x!.validUntil = Date().addingTimeInterval(-3600)
        let (saved,directory) = try completed(request,root:root)
        try Data("corrupted synthetic accepted file".utf8).write(to:directory.appendingPathComponent(saved.clips[0].filename))
        let checked = try await Coordinator(root:root).run(request)
        XCTAssertNotEqual(checked.state,.completed)
        XCTAssertTrue(checked.error?.contains("Completed output changed") == true)
    }
    func testCapabilityExpiryAfterLocalQABlocksNewProviderOperations() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused");request.owner = .taxstone;request.fileToDrive = true
        request.profile.x!.validUntil = Date().addingTimeInterval(2)
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.companions = [:];saved.clips[0].drive = nil
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery()
        let result = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request) {job in
                if job.stage == "local package",job.error == nil {
                    let remaining = job.request.profile.x!.validUntil.timeIntervalSinceNow + 0.05
                    if remaining > 0 {try await Task.sleep(nanoseconds:UInt64(remaining*1_000_000_000))}
                }
            }
        }
        XCTAssertEqual(result.state,.qaPassed)
        XCTAssertTrue(result.error?.contains("expired") == true,result.error ?? "")
        let calls = await provider.calls
        XCTAssertEqual(calls,0,"Freshness must be checked after long local work, before archive/folder/upload writes")
        XCTAssertEqual(result.clips[0].sha256,saved.clips[0].sha256)
    }
    func testCancellationInProgressCallbackPreventsFollowingProviderDispatch() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused");request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.companions = [:];saved.clips[0].drive = nil
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery()
        let task = Task {
            try await Coordinator.$deliveryOverride.withValue(provider) {
                try await Coordinator(root:root).run(request) {job in
                    if job.stage == "original archive verification",job.state != .cancelled {
                        withUnsafeCurrentTask {$0?.cancel()}
                    }
                }
            }
        }
        let result = try await task.value
        XCTAssertEqual(result.state,.cancelled)
        let calls = await provider.calls
        XCTAssertEqual(calls,0)
        XCTAssertEqual(result.clips[0].sha256,saved.clips[0].sha256)
    }
    func testUploadFailureResumesReconcilesAndClearsOnlyResolvedErrorWithoutRendering() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused");request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.stage = "local package";saved.companions = [:]
        saved.clips[0].drive = nil
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let persisted: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
        let output = directory.appendingPathComponent(saved.clips[0].filename)
        let provider = RecoveryDelivery()
        let first = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request) {job in
                if job.stage.hasPrefix("render clip") || job.stage.hasPrefix("QA clip") {throw JoeyError.failed("Accepted media must never be rendered in this test")}
            }
        }
        XCTAssertEqual(first.state,.qaPassed)
        XCTAssertEqual(first.clips[0].failureStage,"Drive clip 1")
        XCTAssertEqual(first.clips[0].error,"Synthetic uncertain upload response")
        XCTAssertNil(first.clips[0].drive)
        // A fresh coordinator must load the failed durable checkpoint. The
        // provider has committed the object; reconciliation returns that object.
        let recovered = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request) {job in
                if job.stage.hasPrefix("render clip") || job.stage.hasPrefix("QA clip") {throw JoeyError.failed("Accepted media must never be rendered in this test")}
            }
        }
        XCTAssertEqual(recovered.id,saved.id);XCTAssertEqual(recovered.state,.completed,recovered.error ?? "")
        XCTAssertNil(recovered.clips[0].failureStage);XCTAssertNil(recovered.clips[0].error)
        XCTAssertEqual(recovered.clips[0].resolvedFailures?.map(\.error),["Synthetic uncertain upload response"])
        XCTAssertEqual(recovered.clips[0].resolvedFailures?.map(\.stage),["Drive clip 1"])
        XCTAssertEqual(recovered.clips[0].qa,persisted.clips[0].qa)
        XCTAssertFalse(FileManager.default.fileExists(atPath:output.path),"The newly completed clip is retained in Drive and removed locally")
        XCTAssertEqual(recovered.clips[0].sha256,saved.clips[0].sha256)
        XCTAssertNoThrow(try BufferPreflight.validateJob(recovered,clip:recovered.clips[0]))
        let creations = await provider.clipCreations, attempts = await provider.clipAttempts
        XCTAssertEqual(creations,1);XCTAssertEqual(attempts,2)
        var unrelated = recovered.clips[0]
        unrelated.failureStage = "QA clip 1";unrelated.error = "Unrelated current failure"
        try Coordinator.acceptDelivery(recovered.clips[0].drive!,for:&unrelated)
        XCTAssertEqual(unrelated.failureStage,"QA clip 1");XCTAssertEqual(unrelated.error,"Unrelated current failure")
        XCTAssertThrowsError(try BufferPreflight.validateJob(recovered,clip:unrelated))
    }
    func testCancellationAfterDispatchedUploadRetainsCheckpointAndReconcilesCommittedObject() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        var request = try Fixtures.request(dir:root,path:"unused");request.owner = .taxstone;request.fileToDrive = true
        var (saved,directory) = try completed(request,root:root)
        saved.state = .qaPassed;saved.companions = [:];saved.clips[0].drive = nil
        try Persistence.save(saved,to:directory.appendingPathComponent("job.json"))
        let provider = RecoveryDelivery(suspendAfterCommit:true)
        let task = Task {
            try await Coordinator.$deliveryOverride.withValue(provider) {
                try await Coordinator(root:root).run(request)
            }
        }
        defer {task.cancel()}
        for _ in 0..<100 {
            if await provider.clipCreations == 1 {break}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        let dispatched = await provider.clipCreations
        XCTAssertEqual(dispatched,1,"Test must cancel after provider dispatch, not before upload")
        task.cancel()
        let cancelled = try await task.value
        XCTAssertEqual(cancelled.state,.cancelled)
        XCTAssertNil(cancelled.clips[0].drive)
        XCTAssertEqual(cancelled.clips[0].sha256,saved.clips[0].sha256)
        let checkpoint: JobRecord = try Persistence.load(directory.appendingPathComponent("job.json"))
        XCTAssertEqual(checkpoint.state,.cancelled);XCTAssertFalse(checkpoint.resumesAutomatically)
        let result = try await Coordinator.$deliveryOverride.withValue(provider) {
            try await Coordinator(root:root).run(request) {job in
                if job.stage.hasPrefix("render clip") {throw JoeyError.failed("Cancellation recovery must not rerender accepted media")}
            }
        }
        XCTAssertEqual(result.state,.completed,result.error ?? "")
        XCTAssertEqual(result.id,saved.id)
        let creations = await provider.clipCreations, attempts = await provider.clipAttempts
        XCTAssertEqual(creations,1);XCTAssertEqual(attempts,2)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent(saved.clips[0].filename).path),
                       "Completed Drive recovery removes only the Joey-owned local clip")
    }

    func testDeterministicQAFailureFailsFastToNeedsAttentionWithoutRerenderingOnRetry() async throws {
        let root = try workspace();defer {try? FileManager.default.removeItem(at:root)}
        let original = root.appendingPathComponent("source.mp4")
        _ = try await Processes.run("ffmpeg",["-nostdin","-v","error","-f","lavfi","-i","testsrc2=s=320x180:r=30:d=2",
            "-f","lavfi","-i","sine=frequency=440:duration=2","-c:v","libx264","-preset","ultrafast","-pix_fmt","yuv420p","-c:a","aac",original.path])
        var request = try Fixtures.request(dir:root,path:original.path)
        request.profile = try Fixtures.landscapeProfile(dir:root)
        request.profile.x!.maxBytes = 10_000
        request.profile.instagram!.maxBytes = 10_000
        let transcriptURL = root.appendingPathComponent("transcript.json")
        try Persistence.save(Transcript(sourceID:request.sourceID,sourceSHA256:try Integrity.sha256(original),duration:2,
            engine:"Synthetic test only",segments:[TranscriptSegment(start:0,end:2,text:"Complete synthetic source.")]),to:transcriptURL)
        request.transcriptPath = transcriptURL.path

        let coordinator = try Coordinator(root:root)
        let first = try await coordinator.run(request)
        XCTAssertEqual(first.state,.failed)
        XCTAssertEqual(first.clips.count,1)
        XCTAssertEqual(first.clips[0].failureStage,"QA clip 1")
        XCTAssertNotNil(first.clips[0].error)

        let scratchDir = await coordinator.directory(for:first.id).appendingPathComponent("scratch/1")
        let initialAttempts = Set(try FileManager.default.contentsOfDirectory(atPath:scratchDir.path))
        XCTAssertEqual(initialAttempts.count,1)

        let qaStages = ReusableSourceDownloadCounter()
        let retried = try await coordinator.run(request) {job in
            if job.stage == "QA clip 1" {await qaStages.increment()}
        }
        let qaStageUpdates = await qaStages.count
        XCTAssertGreaterThan(qaStageUpdates,0)
        XCTAssertEqual(retried.state,.failed)
        XCTAssertEqual(retried.stage,"QA clip 1")
        XCTAssertEqual(JobPresentation(job:retried).status,"Needs attention")
        XCTAssertEqual(retried.clips[0].failureStage,"QA clip 1")
        XCTAssertEqual(retried.clips[0].error,first.clips[0].error)

        let allAttempts = Set(try FileManager.default.contentsOfDirectory(atPath:scratchDir.path))
        let newAttempts = allAttempts.subtracting(initialAttempts)
        XCTAssertEqual(newAttempts.count,1)
        let newAttemptDir = scratchDir.appendingPathComponent(try XCTUnwrap(newAttempts.first))
        XCTAssertFalse(FileManager.default.fileExists(atPath:newAttemptDir.appendingPathComponent("selected.wav").path),
                       "Deterministic QA fail-fast must not invoke Media.render on retry")
        XCTAssertFalse(FileManager.default.fileExists(atPath:newAttemptDir.appendingPathComponent("render.partial.mp4").path),
                       "Deterministic QA fail-fast must not create a new render.partial.mp4 on retry")
    }
}

private actor ReusableSourceDownloadCounter {
    private(set) var count = 0
    func increment() {count += 1}
}

private actor RecoveryDelivery: CoordinatorDelivery {
    var calls = 0
    var downloads = 0
    var artworkCalls = 0
    var clipCreations = 0
    var clipAttempts = 0
    var packageVerifications = 0
    var committed: [String:DriveReceipt] = [:]
    var companionCreations: [String:Int] = [:]
    private var companionFailureTriggered = false
    let suspendAfterCommit: Bool
    let original: URL?
    let archivedSourceBytes: Data?
    let filingFault: String
    let companionFailureName: String?
    let companionFailureAfterCommit: Bool
    let successfulMediaUploads: Bool
    let afterPackageReadback: @Sendable () throws -> Void
    init(suspendAfterCommit: Bool = false, original: URL? = nil, archivedSourceBytes: Data? = nil,
         filingFault: String = "none", companionFailureName: String? = nil,
         companionFailureAfterCommit: Bool = true, successfulMediaUploads: Bool = false,
         afterPackageReadback: @escaping @Sendable () throws -> Void = {}) {
        self.afterPackageReadback = afterPackageReadback
        self.suspendAfterCommit = suspendAfterCommit;self.original = original
        self.archivedSourceBytes = archivedSourceBytes;self.filingFault = filingFault
        self.companionFailureName = companionFailureName;self.companionFailureAfterCommit = companionFailureAfterCommit
        self.successfulMediaUploads = successfulMediaUploads
    }
    func seed(_ receipt: DriveReceipt) {committed[receipt.name] = receipt}
    func metadata(_ id: String) async throws -> [String:Any] {throw JoeyError.failed("Unexpected metadata lookup in synthetic recovery")}
    func downloadOriginal(reference: String, directory: URL) async throws -> URL {
        downloads += 1
        if let archivedSourceBytes {
            let restored = directory.appendingPathComponent("original.mp4")
            try archivedSourceBytes.write(to:restored)
            return restored
        }
        guard let original else {throw JoeyError.failed("Saved original must be reused")}
        return original
    }
    func archive(source: SourceRecord, request: JobRequest) async throws -> DriveReceipt {
        calls += 1;return try syntheticArchiveReceipt(source:source,request:request)
    }
    func episodeFolder(source: SourceRecord, request: JobRequest, jobID: String, existingFolderID: String?, intentURL: URL) async throws -> String {
        calls += 1;return "synthetic_folder_123456789"
    }
    func resolveArtwork(source: SourceRecord, configuration: Configuration, root: URL) async throws -> Artwork {
        artworkCalls += 1
        throw JoeyError.failed("Native synthetic checkpoint must not resolve artwork")
    }
    func verifyPackage(job: JobRecord, directory: URL) async throws {
        calls += 1;packageVerifications += 1
        guard job.hasRequiredCompletionEvidence else {throw JoeyError.failed("Synthetic package incomplete")}
        if filingFault == "final-readback" {throw JoeyError.failed("Synthetic final parent readback failure")}
        if filingFault == "package-verify" {throw JoeyError.failed("Synthetic package verification failure")}
        guard let source = job.source,Records.archiveReceiptMatchesSource(source),
              try Integrity.sha256(URL(fileURLWithPath:source.path)) == source.sha256 else {
            throw JoeyError.failed("Synthetic source archive readback differs")
        }
        for receipt in job.clips.compactMap(\.drive) + Array(job.companions.values) {
            let stored = committed[receipt.name]
            guard stored != nil else {continue} // Historical synthetic receipt has no live-provider fixture.
            let local = job.clips.contains(where:{$0.filename == receipt.name})
                ? try StorageManager.localMediaURL(checkpointDirectory:directory,filename:receipt.name)
                : directory.appendingPathComponent(receipt.name)
            let localHash = try Integrity.sha256(local)
            let identityMatches = stored?.id == receipt.id && stored?.name == receipt.name &&
                stored?.parent == receipt.parent && stored?.bytes == receipt.bytes &&
                stored?.sha256 == receipt.sha256 && stored?.destination == receipt.destination &&
                stored?.permissions == receipt.permissions &&
                stored?.permissionFingerprint == receipt.permissionFingerprint
            guard identityMatches, localHash == receipt.sha256 else {
                throw JoeyError.failed("Synthetic provider bytes differ from current package")
            }
        }
        try afterPackageReadback()
    }
    func reconcileRegister(job: JobRecord, tab: String) async throws -> [String] {
        calls += 1;return DestinationResolver.requiresDUBRegister(job.request) && filingFault != "register" ? job.clips.enumerated().map {"\(tab)!\($0.offset+2):\($0.element.drive!.id)"} : []
    }
    func reconcileTaxstoneRegister(job: JobRecord) async throws -> TaxstoneRegisterEvidence {
        calls += 1
        guard job.request.owner == .taxstone, filingFault != "register" else {
            throw JoeyError.failed("Synthetic Taxstone register failure")
        }
        let rows = try job.clips.map { clip -> TaxstoneRegisterRowReceipt in
            let values = try Records.taxstoneRegisterValues(job:job,clip:clip)
            return TaxstoneRegisterRowReceipt(clipID:clip.id,rowNumber:clip.id+1,
                driveID:clip.drive!.id,clipSHA256:clip.sha256!,clipBytes:clip.bytes!,values:values,
                rowDigest:TaxstoneRegisterContract.rowDigest(values))
        }
        return TaxstoneRegisterEvidence(spreadsheetID:TaxstoneRegisterContract.spreadsheetID,
            tab:TaxstoneRegisterContract.tab,sourceID:job.source!.id,sourceSHA256:job.source!.sha256,
            folderID:job.folderID!,schema:TaxstoneRegisterContract.headers,rows:rows,
            rowsReadBack:rows.count,sourceRowsAfterWrite:rows.count,
            readbackDigest:TaxstoneRegisterContract.readbackDigest(rows),observedAt:Date(),
            provenance:.nativeReconciliation)
    }
    func upload(_ local: URL, name: String?, parent: String, destination: FilingDestination, replaceCompanion: Bool) async throws -> DriveReceipt {
        calls += 1
        let filename = name ?? local.lastPathComponent
        let bytes = Int64(try Data(contentsOf:local).count), hash = try Integrity.sha256(local)
        let interruptCompanion = filename == companionFailureName && !companionFailureTriggered
        if interruptCompanion {
            companionFailureTriggered = true
            if !companionFailureAfterCommit {throw JoeyError.failed("Synthetic interrupted companion: "+filename)}
        }
        if local.pathExtension == "mp4" {
            clipAttempts += 1
            if let existing = committed[filename] {
                guard existing.sha256 == hash,existing.bytes == bytes,existing.parent == parent else {throw JoeyError.failed("Synthetic reconciliation identity changed")}
                if filingFault == "parent" {var wrong = existing;wrong.parent = "incorrect-actual-parent";return wrong}
                return existing
            }
            clipCreations += 1
        } else if committed[filename] == nil {
            companionCreations[filename,default:0] += 1
        }
        let receipt = DriveReceipt(id:"synthetic_"+Integrity.textHash(filename),name:filename,parent:parent,bytes:bytes,
            md5:try Integrity.md5(local),sha256:hash,url:"https://example.invalid/synthetic",permissions:["user:owner"],verifiedAt:Date(),destination:destination,permissionFingerprint:String(repeating:"a",count:64))
        committed[filename] = receipt
        if interruptCompanion {throw JoeyError.failed("Synthetic interrupted companion: "+filename)}
        if local.pathExtension == "mp4",suspendAfterCommit {try await Task.sleep(nanoseconds:60_000_000_000)}
        if local.pathExtension == "mp4", !successfulMediaUploads {throw JoeyError.failed("Synthetic uncertain upload response")}
        return receipt
    }
}

func syntheticArchiveReceipt(source: SourceRecord, request: JobRequest) throws -> DriveReceipt {
    let id = Records.archiveID(source.archiveReference) ?? "synthetic_archive_123456789"
    let destination = try DestinationResolver.resolve(source:source,request:request,asset:.fullEpisode)
    let local = URL(fileURLWithPath:source.path)
    return DriveReceipt(id:id,name:local.lastPathComponent,parent:destination.rootID,
        bytes:source.bytes,md5:try Integrity.md5(local),sha256:source.sha256,
        url:"https://drive.google.com/file/d/\(id)/view",permissions:["user:owner"],
        verifiedAt:Date(),destination:destination,permissionFingerprint:String(repeating:"a",count:64))
}
