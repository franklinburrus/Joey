# Joey Storage Manager

The installed app keeps settings, queues, locks, job checkpoints, QA evidence, manifests and delivery receipts under `~/Library/Application Support/Joey Native`. For new production writes, each job uses `/Volumes/Scratch/joey/jobs/<jobID>/` for its acquired original, local clips, transcript, registered scratch, renders and temporary media. A user-selected source remains at its selected location. A resumed job can reuse its verified internal original and clips. Changing versions does not migrate or sweep historical jobs.

## Settings and measurements

Settings → Storage shows actual free bytes on the working volume and logical sizes of Joey files. Temporary Files includes scratch; Active Processing is a subset of Temporary Files. Protected Data is non-scratch runtime data. Unregistered or uncertain scratch is also protected from deletion. Reclaimable bytes are verified under the processing and worker locks; while another worker owns storage the interface reports verification pending, not an estimate. Refresh remeasures. Clean Now revalidates candidates immediately before removal. Automatic Cleanup defaults to enabled; its setting is read again between attempts. Low Disk Protection cannot be disabled.

Cleanup receipts under `storage-cleanup/` distinguish measured bytes of removed files from the actual filesystem free-space delta. APFS allocation, snapshots and concurrent processes can make these values differ. Neither is inferred from a deletion request alone.

## Ownership, lifecycle and recovery

Only fresh render attempts registered by the coordinator under `jobs/<jobID>/scratch/<clipID>/<UUID>/` are eligible. Permanent `storage-attempts/` receipts bind job, clip, attempt, directory inode/device and captured file identities/hashes. Render JSON diagnostics are retained outside disposable scratch. Cleanup requires the saved accepted clip, matching local SHA-256, retained QA, and either a verified Drive receipt on that clip or a completed job state. Local QA alone does not authorize scratch disposal, so render intermediates remain available until filing evidence exists. Post-delivery removal of accepted MP4s follows the separate receipt rules in REQUIREMENTS §14.

The existing processing lock excludes other coordinators and manual cleanup. Supervised helpers additionally hold shared worker leases; cleanup requires an exclusive worker lease. Native rendering remains under the coordinator lock. A live attempt or failed attempt without an accepted replacement remains protected. After restart an orphan registered attempt may be sealed only when its creator is absent, workers are excluded, its outputs are recognized, and a durable accepted replacement exists. Age and filename alone are never authority. Historical attempts without lifecycle receipts remain protected.

Paths are derived from validated identities, checked for canonical containment, and opened through no-follow directory descriptors. Symlinks, hard links, unknown files, changed identities or hashes, referenced recovery dependencies and malformed records prevent disposal. Deletion uses individual verified unlinks, never recursive directory removal. Partial cleanup can reconcile already absent expendable files. Bookkeeping failure preserves uncertain scratch and must not invalidate already accepted media or block its filing.

## Retained Joe full-episode sources

Joey archives complete Joe originals in Joe Budden Full Episodes (`1KJ0-sjGWNxwIuis_faA5z_FbPUcbjEDD`) before transcription/clipping, preserving original bytes and extension and using names such as `945 — Maximum Punishment.mp4`. Existing byte-equivalent verified archives remain reusable without reuploading or moving them.

User inputs and permanent Drive archives remain protected. Joey can evict its own redundant local source and accepted clips after verifying the archive, package, four companions and applicable creator records. The checkpoint records the exact paths, file identities, outcomes and reasons. Transcripts and delivery evidence survive cleanup. Historical `source-retention.json` receipts do not authorize deletion.

## Capacity protection

Capacity uses actual free filesystem bytes, excluding assumed purgeable space. Production media admission, active writer checks and capacity-wait retries use the mounted Scratch volume and reserve 10,000,000,000 bytes (10 GB). Admission belongs to the stage that will write the data. The coordinator first requires 128 MiB plus reserve for unfinished media work; it does not reserve a speculative new download before checking local or reusable originals. The acquisition adapter retains its duration-based download budget, and Drive original downloads check the exact provider size. After source inspection, remaining retained outputs at the existing encoder ceiling plus allowance and bounded per-attempt WAV/PCM, encoding, faststart and QA storage are admitted against current free capacity, which already accounts for the original. Per-clip checks remain in force. Estimates scale with duration and audio/video workflow; they are not displayed as verified reclaimable bytes.

Passing an acquisition check does not guarantee that the complete job fits. Source bytes may be unknown before download, and downloader remuxing can temporarily hold the source and replacement together. Live writer monitoring preserves the reserve, and subsequent stages may pause accurately for more capacity without discarding the original or accepted work.

A finished canonical own-job original is checked before acquisition's download budget, even when interruption prevented the Coordinator's source checkpoint. Reuse requires matching retained provider metadata, source URL/identity and authoritative duration evidence; measured file duration never proves its own completeness. It still receives normal full source inspection and post-inspection output admission. Conflicting, ambiguous or unfinished originals remain preserved and fail actionably instead of triggering replacement.

Media-writing helpers and native waveform rendering check free capacity every five seconds. A low-capacity interruption drains supervised workers, retains durable job/attempt state, and stops further renders. Already accepted outputs can finish Drive reconciliation without another large local render. An automatic Joe queue attempt checkpoints a storage block and releases the worker for the next episode. The queue saves its cursor before each attempt and retains incomplete episodes for a later pass. Other active jobs poll capacity every 60 seconds without repeatedly rendering or uploading during the wait. Safe automatic cleanup runs before rechecks if enabled. Resume revalidates the unchanged request and all production gates, including capability expiry. Pause cancels the wait; restarting recovers from the existing job and library records. Joe discovery retains its original 30-minute interval and episode 976 baseline.

A later non-storage failure clears the historical capacity-wait marker. For example, expired capability evidence after capacity improves is reported at capability verification rather than repeatedly waiting for storage or overwriting the useful failure. Transcript tail recovery preserves typed low-storage errors so the same coordinator wait/resume mechanism applies.

File hashing consumes and releases each 1 MiB read buffer before the next read, including verified scratch-file hashing through the already-validated descriptor. This bounds buffer retention independently of source size while preserving SHA-256/MD5 results and all existing identity, no-follow and cleanup checks. It does not reclaim protected media or count assumed purgeable capacity.

## Limits

The next stage must fit before verified delivery makes any local media eligible for eviction. If protected media exhausts the working volume, Joey checkpoints the active job and waits for space. Historical scratch, legacy-reuse media/evidence and unregistered process remnants remain untouched unless a future explicitly authorized reconciliation establishes safe disposal. No general-purpose cleanup or permanent background service is installed.
