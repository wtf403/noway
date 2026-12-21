#if os(iOS)
import Foundation
import ParallaxKit
import Observation

/// A completed scene backed by files in app storage.
struct NowayProcessedScene: Identifiable {
    let id: String
    let city: String
    let capturedAt: Date
    let caption: String
    let isMock: Bool
    var isPrivatePassthrough = false
    var originalCapturedAt: Date? = nil
    var verifiedOwner = false
    /// Who made it: this device, or someone else in the community feed.
    let owner: String
    /// The server scene this was installed from, so a re-merge can see it.
    let sourceDirectory: String
    let videoURL: URL
    let coverURL: URL?
    let depth: DepthVideoAsset?
    let splat: FeedClip?

    /// Stable key for favorites. Never a bare sample number.
    var stableKey: String { isMock ? "mock:\(id)" : id }

    /// True when this device uploaded it (owner is the device client id).
    var isMine: Bool { verifiedOwner }
}

struct NowayProcessingJob: Identifiable {
    let id: String
    var status: String
    var progress: Double
    var error: String?
    /// The installed scene a ready job produced, so the processing sheet can
    /// open it. Nil while the job is still running.
    var sceneID: String?

    var phase: String? = nil
    var processingProgress: Double? = nil

    var presentation: NowayJobPresentation {
        NowayJobPresentation(status: status, phase: phase, processingProgress: processingProgress)
    }

    var isReady: Bool { status == "ready" && sceneID != nil }

    /// Still running on the server. An unknown status is not active: a newer
    /// server must not leave an older app showing a spinner forever.
    var isActive: Bool { ["queued", "processing", "downloading"].contains(status) }

    /// Needs attention: it failed, or the server stopped it.
    var needsAttention: Bool { ["failed", "cancelled", "downloadFailed", "connectionLost"].contains(status) }
}

/// Raw persisted forms. They hold only metadata and relative file names so a
/// scene can be rebuilt (or dropped) after a restart.
private struct PersistedScene: Codable {
    let dto: NowaySceneDTO
    let directoryName: String
    var verifiedOwner: Bool? = nil
}

private struct PersistedJob: Codable {
    let id: String
    let status: String
    let progress: Double
    let error: String?
    var city: String? = nil
    var capturedAt: Date? = nil
    var format: String? = nil
    var phase: String? = nil
    var processingProgress: Double? = nil
    var sceneID: String? = nil
}

/// Owns the processing catalog: scene downloads, job submission and polling,
/// persistence and recovery after launch.
@MainActor
@Observable
final class NowayProcessingStore {
    private static var activeStore: NowayProcessingStore?
    static var shared: NowayProcessingStore {
        let binding = NowayAppleAccount.shared.privateResultBinding
        if let activeStore, activeStore.binding?.epoch == binding?.epoch { return activeStore }
        if let previous = activeStore {
            for task in previous.pollingTasks.values { task.cancel() }
            previous.pollingGenerations.removeAll()
            previous.pollingTasks.removeAll()
        }
        let base = NowayProcessingStorage()
        let next = NowayProcessingStore(storage: binding.map { base.forAccount($0) } ?? base,
                                        identity: .pinned(binding))
        activeStore = next
        return next
    }
    private let identity: NowayRequestIdentity
    private var binding: NowayResultBinding? {
        if case .pinned(let binding) = identity { return binding }
        return nil
    }

    private(set) var scenes: [NowayProcessedScene] = []
    private(set) var jobs: [NowayProcessingJob] = []
    private(set) var isLoading = false
    private(set) var isSubmitting = false
    /// Multipart bytes sent for the active submission; nil while preparing
    /// the file, when the transport has no known total, or after settlement.
    private(set) var submissionProgress: Double?
    @ObservationIgnored private var submissionID: UUID?
    /// The header indicates a real catalog refresh, on launch or after a pull.
    private(set) var isSyncing = false
    var error: String?

    /// One page of the community feed, as the server sent it.
    private(set) var recommended: [NowaySceneDTO] = []
    private(set) var nextFeedCursor: String?
    private(set) var isLoadingFeed = false
    /// Archived clips the server still holds, newest archive first. They are
    /// restored from the settings and removed only with the account.
    private(set) var trash: [NowayTrashEntryDTO] = []
    private(set) var isLoadingTrash = false
    /// Ids being removed or restored, so a card cannot be acted on twice.
    private(set) var pendingRemovals: Set<String> = []
    /// The scene a job finished installing in this session, so the gallery
    /// can offer to share it once. Nil after a relaunch: nothing is re-offered.
    private(set) var lastCompletedSceneID: String?

    private let storage: NowayProcessingStorage
    private let session: URLSession
    private let downloader: NowayMediaDownloader
    private var pollingTasks: [String: Task<Void, Never>] = [:]
    private var pollingGenerations: [String: Int] = [:]
    private var persistedScenes: [String: PersistedScene] = [:]
    private var jobMeta: [String: PersistedJob] = [:]
    private var revisions: [String: Int] = [:]
    private var streamGenerations: [String: Int] = [:]
    private var didLoad = false
    /// In-flight refreshes. `isLoading` stays true until every one finishes.
    private var refreshCount = 0

    /// Bounds on how long a job may look active: transport failures, a server
    /// that keeps answering without progress, and how soon a retry resumes.
    private let policy: NowayJobPollingPolicy
    /// `session` and `mediaDownloader` are injectable so fixture-based
    /// regression checks can drive the store without a live server.
    init(
        storage: NowayProcessingStorage = NowayProcessingStorage(),
        session: URLSession = .noway,
        mediaDownloader: NowayMediaDownloader? = nil,
        identity: NowayRequestIdentity = .current,
        policy: NowayJobPollingPolicy = .default
    ) {
        self.identity = identity
        self.storage = storage
        self.session = session
        self.policy = policy
        self.downloader = mediaDownloader ?? NowayMediaDownloader(session: session, identity: identity)
    }

    #if DEBUG
    /// Dedicated offline store for the processing-sheet canvas preview. Never
    /// mutates the person's library or submits a real clip.
    private var previewOnly = false
    private var previewVideo: URL?
    static let stagePreview: NowayProcessingStore = {
        let demo = NowayProcessingStore(storage: NowayProcessingStorage(root:
            FileManager.default.temporaryDirectory.appendingPathComponent("NowayStatusPreview")))
        demo.previewOnly = true
        demo.previewVideo = Bundle.main.url(forResource: "1", withExtension: "mp4", subdirectory: "FeedVideos")
        demo.jobs = [
            .init(id: "allocation", status: "queued", progress: 0, phase: "allocating"),
            .init(id: "inference", status: "processing", progress: 0, phase: "processing", processingProgress: 0.375),
            .init(id: "transfer", status: "processing", progress: 0, phase: "transferring"),
            .init(id: "install", status: "downloading", progress: 0)
        ]
        return demo
    }()
    #endif

    // MARK: - Public API

    /// Restores the persisted catalog and jobs from disk without any network
    /// access, polling or job resumption. Gallery calls this on launch and
    /// then calls `refresh()` to reach the preparation server.
    func loadSavedScenes() {
        loadIfNeeded()
    }

    /// Loads persisted state once, then fetches the catalog and recovers jobs.
    func refresh() async {
        #if DEBUG
        if previewOnly { return }
        #endif
        loadIfNeeded()
        refreshCount += 1
        isLoading = true
        if refreshCount == 1 { error = nil }
        defer {
            refreshCount -= 1
            if refreshCount == 0 { isLoading = false }
        }

        let client = makeClient()
        // Account-owned results only; a public catalog must not populate Home.
        resumePendingJobs()
        async let jobSync: Void = syncJobs(client: client)
        do {
            let own = try await client.myScenes(owner: NowayPreferences.clientID)
            await merge(own, client: client)
        } catch where Self.isCancellation(error) {
            return
        } catch {
            self.error = message(for: error)
        }
        saveQuietly(Array(persistedScenes.values), to: storage.scenesFile)
        await jobSync
    }

    /// Catalog refresh reports no byte or item totals. Present activity only
    /// for the request's lifetime rather than simulating progress with a timer.
    func syncVisibly() async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        await refresh()
    }

    /// Replaces the job list with the server's for this device, so the gallery
    /// shows what is really preparing instead of what this install once saw.
    /// Uploads the server does not know (a different server address, an older
    /// job) stay, so nothing the person recorded silently disappears. When the
    /// server cannot be reached the local list is kept as it is.
    private func syncJobs(client: NowayAPIClient) async {
        let owner = NowayPreferences.clientID
        let atStart = revisions
        guard let remote = try? await client.jobs(owner: owner) else {
            resumePendingJobs()
            return
        }
        // A delayed list must never roll a live stream or an in-flight download back.
        // Consume oldest first so newly discovered jobs end up newest-first.
        for dto in remote.reversed() where pollingTasks[dto.id] == nil
            && revisions[dto.id, default: 0] == atStart[dto.id, default: 0] {
            apply(dto)
        }
        persistJobs()
        resumePendingJobs()
    }

    /// Loads the first page of the community feed. Failures are kept quiet:
    /// the feed is an extra, and the gallery still shows this device's scenes.
    func refreshFeed() async {
        loadIfNeeded()
        let client = makeClient()
        do {
            let page = try await client.feed()
            applyFeed(page)
        } catch where Self.isCancellation(error) {
            return
        } catch {
            // Leave the previous page in place rather than emptying the feed.
        }
    }

    /// Appends the next feed page, if the server's last page had a cursor.
    func loadMoreFeed() async {
        guard let cursor = nextFeedCursor, !isLoadingFeed else { return }
        isLoadingFeed = true
        defer { isLoadingFeed = false }
        do {
            let page = try await makeClient().feed(cursor: cursor)
            applyFeed(page, replacing: false)
        } catch where Self.isCancellation(error) {
            return
        } catch {
            nextFeedCursor = nil
        }
    }

    private func applyFeed(_ page: NowayFeedResponse, replacing: Bool = true) {
        let existing = replacing ? [] : recommended
        var seen = Set(existing.map(\.id))
        var merged = existing
        for scene in page.scenes where seen.insert(scene.id).inserted {
            merged.append(scene)
        }
        recommended = merged
        nextFeedCursor = page.nextCursor
    }

    /// This device's installed scenes: uploads it made plus legacy scenes
    /// from before the server reported an owner.
    var myScenes: [NowayProcessedScene] {
        scenes.filter(\.isMine)
    }

    /// The server job behind an installed scene, so the app can remove or
    /// restore exactly what it shows.
    func serverJobID(for sceneID: String) -> String? {
        if jobs.contains(where: { $0.id == sceneID && $0.sceneID == sceneID }) {
            return sceneID
        }
        return jobs.first(where: { $0.sceneID == sceneID })?.id
    }

    /// Other people's scenes, in the order the recommendation feed lists
    /// them. The demo catalog is skipped: its media ships with the app.
    var communityScenes: [NowayProcessedScene] {
        let mine = NowayPreferences.clientID
        let wanted = recommended
            .filter { !($0.owner ?? "").isEmpty && $0.owner != mine }
            .map(\.id)
        var byID: [String: NowayProcessedScene] = [:]
        for scene in scenes where !scene.isMine { byID[scene.id] = scene }
        return wanted.compactMap { byID[$0] }
    }

    func privateRecordingDirectory() throws -> URL {
        try identity.requireCurrentBinding()
        guard let directory = storage.recordingsDirectory else { throw CancellationError() }
        return directory
    }

    func containsPrivateRecording(_ url: URL) -> Bool {
        (try? privateRecordingDirectory()) != nil && storage.containsRecording(url)
    }

    var privateDraftKey: String? {
        guard (try? privateRecordingDirectory()) != nil, let scope = binding?.scope else { return nil }
        return "noway.last-unsubmitted-capture." + scope
    }

    /// Sends the clip and returns the job id once the service accepts it, so
    /// the caller can report success instead of guessing from `error`.
    @discardableResult
    func submit(
        videoURL: URL,
        city: String? = nil,
        capturedAt: Date = .now,
        format: String? = nil,
        retryOf: String? = nil
    ) async -> String? {
        loadIfNeeded()
        guard !isSubmitting else { return nil }
        let authorizedSource: Bool
        if let retryOf {
            // Retry inputs must be this account's exact retained job source.
            authorizedSource = (try? privateRecordingDirectory()) != nil
                && jobSource(retryOf)?.standardizedFileURL == videoURL.standardizedFileURL
        } else {
            authorizedSource = containsPrivateRecording(videoURL)
        }
        guard authorizedSource else {
            error = "This recording does not belong to the current library."
            return nil
        }
        let activeID = UUID()
        submissionID = activeID
        submissionProgress = nil
        isSubmitting = true
        error = nil
        defer {
            submissionID = nil
            submissionProgress = nil
            isSubmitting = false
        }

        let client = makeClient()
        // `client_id` is the server's idempotency key: a replay returns the
        // existing job. It must be unique per upload, or every later clip
        // would replay the first one. `owner` stays the install id so the
        // feed still groups this device's scenes together.
        let owner = NowayPreferences.clientID
        let scope = NowayUploadOrigin.acceptsSession(for: client.baseURL.appendingPathComponent("v1/jobs"))
            ? NowayAppleAccount.shared.captureAccountScope : "guest"
        do {
            let selectedFormat: String
            if let format { selectedFormat = format }
            else if NowayPreferences.mockMP4Capture,
                    NowayUploadOrigin.acceptsSession(for: client.baseURL.appendingPathComponent("v1/jobs")),
                    await client.advertisesMockMP4Capture() {
                // Explicit developer choice: an ordinary movie through the
                // mock passthrough pipeline, never labelled as spatial.
                // Only when the signed-in service itself advertises mp4-v1.
                selectedFormat = "mp4-v1"
            } else {
                if NowayPreferences.mockMP4Capture { self.error = NowayLocalized(
                    "This service does not offer mock MP4 capture; the clip was prepared for its default pipeline.") }
                selectedFormat = try await client.captureFormat()
            }
            // Stable across a dropped 201 and relaunch, but a deliberate retry
            // of a terminal failed/cancelled job gets a distinct new attempt.
            let clientID = try await Task.detached(priority: .utility) {
                try NowayCaptureAttempt.id(videoURL: videoURL, endpoint: client.baseURL,
                    owner: owner, accountScope: scope, retryOf: retryOf)
            }.value
            let dto = try await client.submit(
                videoURL: videoURL, city: city,
                capturedAt: capturedAt, clientID: clientID, format: selectedFormat,
                owner: owner,
                onBodyProgress: { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.submissionID == activeID,
                              fraction > (self.submissionProgress ?? -1) else { return }
                        self.submissionProgress = fraction
                    }
                }
            )
            try identity.requireCurrentBinding()
            apply(dto)
            saveSource(videoURL, for: dto.id)
            if var meta = jobMeta[dto.id] {
                meta.city = city
                meta.capturedAt = capturedAt
                meta.format = selectedFormat
                jobMeta[dto.id] = meta
            } else {
                jobMeta[dto.id] = PersistedJob(
                    id: dto.id, status: dto.status, progress: dto.progress,
                    error: dto.error, city: city, capturedAt: capturedAt, format: selectedFormat,
                    sceneID: dto.scene?.id
                )
            }
            persistJobs()
            startPolling(jobID: dto.id)
            return dto.id
        } catch where Self.isCancellation(error) {
            return nil
        } catch {
            self.error = message(for: error)
            return nil
        }
    }

    /// Retries a job in place: the same server job, with the upload it already
    /// holds. Nothing is sent again, so no second job or scene appears.
    func retry(jobID: String) async {
        loadIfNeeded()
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        error = nil
        if job.needsAttention {
            // A job that looked unresponsive just failed to answer; give the
            // server a moment before asking again so a quick tap does not
            // immediately exhaust the failure budget a second time.
            if job.status == "connectionLost" {
                do { try await Task.sleep(for: policy.retryDelay) } catch { return }
            }
            // Optimistically requeue so the card leaves its error state now;
            // the server's answer replaces this snapshot when it arrives.
            setStatus("queued", error: nil, for: jobID)
            startPolling(jobID: jobID)
            do {
                let dto = try await makeClient().retryJob(id: jobID)
                apply(dto)
            } catch where Self.isCancellation(error) {
                return
            } catch NowayAPIError.http(status: 404, message: _) {
                // The server no longer has this job; say so instead of polling
                // an id that will never answer.
                setStatus("failed", error: "This clip is no longer on the server. Record it again.", for: jobID)
            } catch {
                self.error = message(for: error)
                // Keep watching: the requeue may have reached the server even
                // when its reply did not reach the iPhone.
            }
            persistJobs()
            return
        }
        startPolling(jobID: jobID)
    }

    /// Local status change that keeps the job's id, source and metadata.
    private func setStatus(_ status: String, error: String?, for jobID: String) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].status = status
        jobs[index].error = error
        jobs[index].phase = nil
        jobs[index].processingProgress = nil
        revisions[jobID, default: 0] += 1
    }

    func cancel(jobID: String) async {
        pollingGenerations[jobID, default: 0] += 1
        pollingTasks[jobID]?.cancel()
        pollingTasks[jobID] = nil
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].isActive else { return }
        if jobs[index].status == "downloading" {
            jobs[index].status = "downloadFailed"
            jobs[index].error = nil
            revisions[jobID, default: 0] += 1
            persistJobs()
            return // already processed remotely; Retry resumes just the download
        }
        let cancelGeneration = pollingGenerations[jobID]
        do {
            let dto = try await makeClient().cancelJob(id: jobID)
            guard pollingGenerations[jobID] == cancelGeneration, dto.id == jobID else { return }
            apply(dto)
            if jobs.first(where: { $0.id == jobID })?.isActive == true {
                startPolling(jobID: jobID) // server may already have the result
            }
        } catch where Self.isCancellation(error) {
            return
        } catch {
            guard pollingGenerations[jobID] == cancelGeneration else { return }
            // The server could not be reached: still stop polling locally so
            // the job does not spin forever, but keep the error visible.
            if let current = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[current].status = "connectionLost"
                jobs[current].error = message(for: error)
            }
            self.error = message(for: error)
        }
        persistJobs()
    }

    // MARK: - Removing & restoring

    /// Archives a clip: it leaves the gallery now and stays archived until
    /// its account is deleted. Returns whether the server accepted it;
    /// on failure nothing local is dropped and `error` says why.
    @discardableResult
    func remove(sceneID: String) async -> Bool {
        loadIfNeeded()
        guard let jobID = serverJobID(for: sceneID) else { return false }
        return await remove(jobID: jobID, sceneID: sceneID)
    }

    /// Removes a clip by its server job id. `sceneID` is the installed scene
    /// to drop, when it is known.
    @discardableResult
    func remove(jobID: String, sceneID: String? = nil) async -> Bool {
        loadIfNeeded()
        let sceneID = sceneID ?? jobs.first(where: { $0.id == jobID })?.sceneID
        guard !pendingRemovals.contains(jobID) else { return false }
        pendingRemovals.insert(jobID)
        defer { pendingRemovals.remove(jobID) }
        error = nil
        do {
            try await makeClient().removeJob(id: jobID, owner: NowayPreferences.clientID)
        } catch where Self.isCancellation(error) {
            return false
        } catch {
            self.error = message(for: error)
            return false
        }
        // The server has it; stop its stream and drop it from every list.
        pollingGenerations[jobID, default: 0] += 1
        pollingTasks[jobID]?.cancel()
        pollingTasks[jobID] = nil
        jobs.removeAll { $0.id == jobID }
        if let sceneID {
            scenes.removeAll { $0.id == sceneID }
            persistedScenes[sceneID] = nil
        }
        jobMeta[jobID] = nil
        // The source stays while the clip can still be restored, so a restore
        // does not lose its retry copy; the download is fetched again then.
        saveQuietly(Array(persistedScenes.values), to: storage.scenesFile)
        persistJobs()
        await refreshTrash()
        return true
    }

    /// Reloads the trash from the server.
    func refreshTrash() async {
        isLoadingTrash = true
        defer { isLoadingTrash = false }
        do {
            trash = try await makeClient().trash(owner: NowayPreferences.clientID)
        } catch where Self.isCancellation(error) {
            return
        } catch {
            // Keep the previous list: the settings screen still shows what it
            // knew, and the server keeps the clips regardless.
        }
    }

    /// Brings a removed clip back into the gallery.
    @discardableResult
    func restore(jobID: String) async -> Bool {
        guard trash.contains(where: { $0.job.id == jobID }) else { return false }
        error = nil
        do {
            let dto = try await makeClient().restoreJob(id: jobID, owner: NowayPreferences.clientID)
            apply(dto)
            trash.removeAll { $0.job.id == jobID }
            persistJobs()
            // Install the scene again (the download was fetched anew), unless
            // it is still on disk from before the removal.
            if let scene = dto.scene, isRealResult(scene) {
                let installer = makeInstaller(client: makeClient())
                let installed: NowayInstalledScene?
                if scenes.contains(where: { $0.id == scene.id }) {
                    installed = try? installer.installed(for: scene)
                } else {
                    installed = try? await installer.install(scene)
                }
                if let installed {
                    upsertScene(scene, installed: installed)
                    saveQuietly(Array(persistedScenes.values), to: storage.scenesFile)
                }
            }
            await refresh()
            return true
        } catch where Self.isCancellation(error) {
            return false
        } catch {
            self.error = message(for: error)
            await refreshTrash()
            return false
        }
    }

    // MARK: - Loading & persistence

    private func loadIfNeeded() {
        guard !didLoad else { return }
        if let binding, NowayAppleAccount.shared.privateResultBinding?.epoch != binding.epoch { return }
        didLoad = true

        let storedScenes = storage.load([PersistedScene].self, from: storage.scenesFile) ?? []
        for persisted in storedScenes {
            persistedScenes[persisted.dto.id] = persisted
        }
        scenes = storedScenes.compactMap { rebuild($0) }
            .sorted { $0.capturedAt > $1.capturedAt }

        let storedJobs = storage.load([PersistedJob].self, from: storage.jobsFile) ?? []
        jobs = storedJobs.map {
            NowayProcessingJob(
                id: $0.id, status: $0.status, progress: $0.progress, error: $0.error,
                sceneID: $0.sceneID, phase: $0.phase, processingProgress: $0.processingProgress
            )
        }
        for job in storedJobs { jobMeta[job.id] = job }
        pruneSources()

        // A crash can leave staging directories behind; they are never ready.
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: storage.stagingDirectory, includingPropertiesForKeys: nil
        ) {
            for entry in entries { try? FileManager.default.removeItem(at: entry) }
        }
    }

    /// Deletes saved retry copies nothing can use: a copy of a finished job,
    /// and a copy whose job is no longer in the persisted queue. Unknown ids
    /// are kept for a week first, in case the queue file was lost, and the
    /// copies of failed or interrupted jobs stay since Retry resumes from them.
    private func pruneSources() {
        let directory = storage.root.appendingPathComponent("Sources", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        guard !entries.isEmpty else { return }
        let stale = Date.now.addingTimeInterval(-7 * 24 * 60 * 60)
        for entry in entries {
            let name = entry.deletingPathExtension().lastPathComponent
            let status = jobs.first(where: { $0.id == name })?.status
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .now
            let obsolete = status == "ready" || (status == nil && modified < stale)
            if obsolete { try? FileManager.default.removeItem(at: entry) }
        }
    }

    /// Older real MP4 servers called passthrough "mock"; the installer still
    /// requires the account binding, exact job URLs and matching movie bytes.
    private func isRealResult(_ dto: NowaySceneDTO) -> Bool {
        dto.id.hasPrefix("job-") && UUID(uuidString: String(dto.id.dropFirst(4))) != nil &&
        (dto.format == "mp4-v1" || (!dto.isMock && ["depth-video-v1", "splat-video-v1"].contains(dto.format)))
    }

    private func merge(_ remote: [NowaySceneDTO], client: NowayAPIClient) async {
        let installer = makeInstaller(client: client)
        for dto in remote where isRealResult(dto) {
            if jobs.contains(where: { $0.sceneID == dto.id && $0.status == "downloading" && pollingTasks[$0.id] != nil }) {
                continue // the job is already installing this scene
            }
            do {
                try identity.requireCurrentBinding()
                let installed: NowayInstalledScene
                if scenes.contains(where: { $0.id == dto.id }) {
                    installed = try installer.installed(for: dto)
                } else {
                    installed = try await installer.install(dto)
                }
                upsertScene(dto, installed: installed)
            } catch is CancellationError {
                return
            } catch {
                self.error = message(for: error)
            }
        }
        scenes.sort { $0.capturedAt > $1.capturedAt }
    }

    /// Rebinds a persisted scene to its on-disk files, dropping it if any
    /// manifest-referenced file is missing.
    private func rebuild(_ persisted: PersistedScene) -> NowayProcessedScene? {
        // Older cache entries could originate in the public catalog. Retain
        // their files; consider them owned only after the private API says so.
        guard persisted.verifiedOwner == true, isRealResult(persisted.dto) else { return nil }
        let installer = NowaySceneInstaller(
            baseURL: NowayAPIConfiguration.baseURL,
            storage: storage,
            downloader: downloader
        )
        let installed: NowayInstalledScene
        do {
            try identity.requireCurrentBinding()
            installed = try installer.installed(for: persisted.dto)
        } catch is CancellationError {
            // A stale store can race a sign-out/switch. It no longer gets to
            // publish or delete an otherwise valid account-specific result.
            return nil
        } catch {
            // Only the currently verified namespace can clean up its own
            // malformed result. Never adopt or remove an unscoped movie.
            let ownsPrivateCache = binding?.scope != nil && storage.privateAccountScope == binding?.scope
            if persisted.dto.format == "mp4-v1" && !ownsPrivateCache { return nil }
            storage.removeScene(id: persisted.dto.id)
            persistedScenes[persisted.dto.id] = nil
            return nil
        }
        let ready = installed.readyAssets()
        return NowayProcessedScene(
            id: persisted.dto.id, city: persisted.dto.city,
            capturedAt: persisted.dto.capturedAt, caption: persisted.dto.caption,
            isMock: false, isPrivatePassthrough: persisted.dto.format == "mp4-v1",
            originalCapturedAt: persisted.dto.originalCapturedAt, verifiedOwner: true, owner: persisted.dto.owner ?? "",
            sourceDirectory: persisted.directoryName,
            videoURL: ready.videoURL, coverURL: ready.coverURL,
            depth: ready.depth, splat: ready.splat
        )
    }

    private func persistJobs() {
        let persisted = jobs.map {
            var meta = jobMeta[$0.id] ?? PersistedJob(
                id: $0.id, status: $0.status, progress: $0.progress, error: $0.error
            )
            meta = PersistedJob(
                id: $0.id, status: $0.status, progress: $0.progress, error: $0.error,
                city: meta.city, capturedAt: meta.capturedAt, format: meta.format,
                phase: $0.phase, processingProgress: $0.processingProgress,
                sceneID: $0.sceneID ?? meta.sceneID
            )
            jobMeta[$0.id] = meta
            return meta
        }
        saveQuietly(persisted, to: storage.jobsFile)
    }

    /// Saves local state and keeps a failure visible in the gallery instead of
    /// dropping it: a scene that cannot be written is lost on the next launch.
    private func saveQuietly<T: Encodable>(_ value: T, to url: URL) {
        do {
            try storage.save(value, to: url)
        } catch {
            self.error = "Could not save on this iPhone: \(message(for: error))"
        }
    }

    // MARK: - Job polling

    private func resumePendingJobs() {
        for job in jobs where job.isActive {
            // A refresh must not restart a poll that is already running: the
            // cancelled request would surface as a bogus failure.
            guard pollingTasks[job.id] == nil else { continue }
            startPolling(jobID: job.id)
        }
    }

    private func apply(_ dto: NowayJobDTO) {
        revisions[dto.id, default: 0] += 1
        let sceneID = dto.scene?.id
        let cached = sceneID.map { id in scenes.contains { $0.id == id } } ?? false
        let status = dto.isReadyWithoutScene ? "failed" : (dto.status == "ready" && !cached ? "downloading" : dto.status)
        let updated = NowayProcessingJob(id: dto.id, status: status,
            progress: min(1, max(0, dto.progress)),
            error: dto.isReadyWithoutScene ? "Preparation finished without a result." : dto.error,
            sceneID: sceneID, phase: dto.phase, processingProgress: dto.processingProgress)
        if let index = jobs.firstIndex(where: { $0.id == dto.id }) {
            jobs[index] = updated
        } else {
            jobs.insert(updated, at: 0)
        }
    }

    private func startPolling(jobID: String) {
        pollingTasks[jobID]?.cancel()
        let generation = (pollingGenerations[jobID] ?? 0) + 1
        pollingGenerations[jobID] = generation
        pollingTasks[jobID] = Task { [weak self] in
            await self?.poll(jobID: jobID, generation: generation)
        }
    }

    private func poll(jobID: String, generation: Int) async {
        // Only the newest task for this job may clear its own reference, so a
        // restarted poll is not orphaned by the previous task's cleanup.
        defer {
            if pollingGenerations[jobID] == generation {
                pollingTasks[jobID] = nil
            }
        }
        let client = makeClient()
        var failures = 0
        var step = 0

        // Leave connections free for uploads and result downloads on HTTP/1 proxies.
        // Extra jobs still update through ordinary GETs and never spin up a worker.
        if streamGenerations.count < 2 || streamGenerations[jobID] != nil {
            streamGenerations[jobID] = generation
            defer { if streamGenerations[jobID] == generation { streamGenerations[jobID] = nil } }
            do {
                try await client.jobEvents(id: jobID) { dto in
                    try await self.consume(dto, jobID: jobID, generation: generation, client: client)
                }
                return // stream closes normally only on a terminal snapshot
            } catch where Self.isCancellation(error) { return }
            catch { /* Older servers and interrupted streams resume with authoritative GETs. */ }
        }

        // The server answering is not the same as the job advancing. Track the
        // last observable change so a frozen job becomes a retry state instead
        // of a spinner that runs forever.
        var lastSignature: String?
        var lastChange = ContinuousClock.now
        while !Task.isCancelled && pollingGenerations[jobID] == generation {
            do {
                let dto = try await client.job(id: jobID)
                try await consume(dto, jobID: jobID, generation: generation, client: client)
                if dto.isTerminal { return }
                failures = 0
                let signature = NowayJobPollingPolicy.signature(
                    status: dto.status, phase: dto.phase, progress: dto.progress,
                    processingProgress: dto.processingProgress,
                    sceneID: dto.scene?.id, error: dto.error)
                if signature != lastSignature {
                    lastSignature = signature
                    lastChange = .now
                } else if policy.isStalled(unchangedFor: lastChange.duration(to: .now)) {
                    guard pollingGenerations[jobID] == generation else { return }
                    markUnresponsive(jobID: jobID, error: NowayLocalized(
                        "The server has not reported progress. Check your connection and retry."))
                    return
                }
            } catch where Self.isCancellation(error) {
                return
            } catch {
                failures += 1
                if policy.exhausted(afterFailures: failures) {
                    guard pollingGenerations[jobID] == generation else { return }
                    markUnresponsive(jobID: jobID, error: message(for: error))
                    return
                }
            }
            let delay = policy.pollDelay(afterSuccesses: step)
            step += 1
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }

    /// Stops an active job from spinning while keeping its id and source, so
    /// Retry resumes observing the same server job instead of submitting again.
    private func markUnresponsive(jobID: String, error: String) {
        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[index].status = "connectionLost"
            jobs[index].error = error
            revisions[jobID, default: 0] += 1
        }
        persistJobs()
    }

    private func consume(_ dto: NowayJobDTO, jobID: String, generation: Int,
                         client: NowayAPIClient) async throws {
        guard dto.id == jobID else { throw NowayAPIError.invalidResponse }
        try Task.checkCancellation()
        guard pollingGenerations[jobID] == generation else { throw CancellationError() }
        apply(dto)
        persistJobs()
        guard dto.status == "ready", let scene = dto.scene else { return }
        guard isRealResult(scene) else {
            if let index = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[index].status = "downloadFailed"
                jobs[index].error = "The server did not return a real video."
            }
            persistJobs()
            return
        }
        do {
            if !scenes.contains(where: { $0.id == scene.id }) {
                let installed = try await makeInstaller(client: client).install(scene)
                try Task.checkCancellation()
                guard pollingGenerations[jobID] == generation else { throw CancellationError() }
                upsertScene(scene, installed: installed)
                saveQuietly(Array(persistedScenes.values), to: storage.scenesFile)
                lastCompletedSceneID = scene.id
            }
            apply(dto) // ready only after the installed validated files exist
            removeSource(for: jobID)
        } catch where Self.isCancellation(error) {
            throw CancellationError()
        } catch {
            if let index = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[index].status = "downloadFailed"
                jobs[index].error = message(for: error)
            }
        }
        persistJobs()
    }

    /// Inserts or replaces a scene by id so a refresh racing a finishing job
    /// cannot show the same scene twice.
    private func upsertScene(_ dto: NowaySceneDTO, installed: NowayInstalledScene) {
        let ready = installed.readyAssets()
        let scene = NowayProcessedScene(
            id: dto.id, city: dto.city, capturedAt: dto.capturedAt,
            caption: dto.caption, isMock: false, isPrivatePassthrough: dto.format == "mp4-v1",
            originalCapturedAt: dto.originalCapturedAt, verifiedOwner: true, owner: dto.owner ?? "",
            sourceDirectory: installed.directory.lastPathComponent,
            videoURL: ready.videoURL, coverURL: ready.coverURL,
            depth: ready.depth, splat: ready.splat
        )
        if let index = scenes.firstIndex(where: { $0.id == dto.id }) {
            scenes[index] = scene
        } else {
            scenes.insert(scene, at: 0)
        }
        persistedScenes[dto.id] = PersistedScene(
            dto: dto, directoryName: installed.directory.lastPathComponent, verifiedOwner: true
        )
    }

    // MARK: - Helpers

    private func makeClient() -> NowayAPIClient {
        NowayAPIClient(baseURL: NowayAPIConfiguration.baseURL, session: session, identity: identity)
    }

    private func makeInstaller(client: NowayAPIClient) -> NowaySceneInstaller {
        NowaySceneInstaller(baseURL: client.baseURL, storage: storage, downloader: downloader)
    }

    /// The submitted clip is copied next to the job metadata so a failed job
    /// can be retried after a relaunch.
    private func sourceBase(_ id: String) -> URL {
        storage.root.appendingPathComponent("Sources", isDirectory: true)
            .appendingPathComponent(NowayProcessingStorage.safeComponent(id))
    }

    private func jobSource(_ id: String) -> URL? {
        let base = sourceBase(id)
        // Older versions saved an extensionless file. Keep that retry path, but
        // new captures preserve their media type for AVFoundation decoding.
        return (["mov", "mp4", "m4v"].map { base.appendingPathExtension($0) } + [base])
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func sourceURL(for jobID: String) -> URL? {
        #if DEBUG
        if previewOnly { return previewVideo }
        #endif
        if let original = jobSource(jobID) { return original }
        guard let id = jobs.first(where: { $0.id == jobID })?.sceneID else { return nil }
        return scenes.first(where: { $0.id == id })?.videoURL
    }

    private func saveSource(_ videoURL: URL, for jobID: String) {
        let ext = videoURL.pathExtension.lowercased()
        let url = sourceBase(jobID).appendingPathExtension(["mov","mp4","m4v"].contains(ext) ? ext : "mov")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.copyItem(at: videoURL, to: url)
                // A retry uses this copy. Preserve provenance even if the file
                // provider did not copy extended attributes.
                if let stamp = NowayOriginalCaptureDate.read(videoURL) {
                    NowayOriginalCaptureDate.mark(url, timestamp: stamp)
                }
            }
        } catch {
            self.error = "The clip was submitted, but its local preview could not be saved."
        }
    }

    private func removeSource(for jobID: String) {
        if let original = jobSource(jobID) { try? FileManager.default.removeItem(at: original) }
    }

    private func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// A task cancelled mid-request surfaces as `URLError.cancelled`, not
    /// `CancellationError`; treating it as a failure wrote "cancelled" into
    /// the job error and the processing sheet.
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return Task.isCancelled
    }
}
#endif
