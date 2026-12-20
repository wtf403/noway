#if os(iOS)
import AVFoundation
import Foundation
import ParallaxKit

/// A fully downloaded and validated scene directory. Sendable so it can cross
/// back to the main actor; playable app types are built there.
struct NowayInstalledScene: Sendable {
    enum Kind: Sendable {
        case splat(video: String, clipNumber: Int)
        case depth(DepthTrackManifest)
        case movie
    }
    let scene: NowaySceneDTO
    let directory: URL
    let coverFilename: String?
    let videoFilename: String
    let kind: Kind
}

/// A fully downloaded scene: metadata plus the playable assets.
struct NowayReadyAssets {
    let scene: NowaySceneDTO
    let directory: URL
    let coverURL: URL?
    let videoURL: URL
    let splat: FeedClip?
    let depth: DepthVideoAsset?
}

/// Downloads every file a manifest references into a staging directory,
/// validates it, then atomically installs it as the scene directory.
struct NowaySceneInstaller: Sendable {
    let baseURL: URL
    let storage: NowayProcessingStorage
    let downloader: NowayMediaDownloader

    init(
        baseURL: URL,
        storage: NowayProcessingStorage,
        downloader: NowayMediaDownloader = NowayMediaDownloader()
    ) {
        self.baseURL = baseURL
        self.storage = storage
        self.downloader = downloader
    }

    func install(_ scene: NowaySceneDTO) async throws -> NowayInstalledScene {
        let staging = try storage.makeStagingDirectory(id: scene.id)
        do {
            let installed = try await download(scene, into: staging, movieSession: downloader.identity.movieSession)
            return try await commit(installed, staging: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Check the live scope at the atomic promotion boundary for every
    /// format. An old spatial download must not publish after a switch either.
    @MainActor private func commit(_ installed: NowayInstalledScene, staging: URL) throws -> NowayInstalledScene {
        try Task.checkCancellation()
        try downloader.identity.requireCurrentBinding()
        let scene = installed.scene
        if scene.format == "mp4-v1" { return try commitMovie(scene, staging: staging) }
        try storage.commit(staging, for: scene.id)
        return NowayInstalledScene(scene: scene, directory: storage.sceneDirectory(id: scene.id),
                                   coverFilename: installed.coverFilename, videoFilename: installed.videoFilename,
                                   kind: installed.kind)
    }

    /// Synchronous on the owner actor: an intervening sign-out/switch cannot
    /// publish old bytes under the new account, or promote a cancelled result.
    @MainActor private func commitMovie(_ scene: NowaySceneDTO, staging: URL) throws -> NowayInstalledScene {
        try Task.checkCancellation()
        guard case .pinned(let binding?) = downloader.identity,
              storage.privateAccountScope == binding.scope,
              NowayAppleAccount.shared.privateResultBinding?.epoch == binding.epoch else {
            throw CancellationError()
        }
        let destination = storage.sceneDirectory(id: scene.id)
        if FileManager.default.fileExists(atPath: destination.path) {
            let old = try MovieManifest.parse(Data(contentsOf: destination.appendingPathComponent("manifest.json")))
            let new = try MovieManifest.parse(Data(contentsOf: staging.appendingPathComponent("manifest.json")))
            guard old.source_sha256.lowercased() == new.source_sha256.lowercased(),
                  old.source_bytes == new.source_bytes else {
                throw NowayAPIError.invalidData("The result changed for a previously installed job.")
            }
        }
        try storage.commit(staging, for: scene.id)
        return try validate(scene, directory: destination)
    }

    /// Rebuilds playable assets from an already-installed scene directory.
    @MainActor func installed(for scene: NowaySceneDTO) throws -> NowayInstalledScene {
        if scene.format == "mp4-v1" {
            try downloader.identity.requireCurrentBinding()
            guard case .pinned(let binding?) = downloader.identity, binding.scope == storage.privateAccountScope
            else { throw NowayAPIError.invalidData("Private movies cannot be restored in an unbound library.") }
        }
        return try validate(scene, directory: storage.sceneDirectory(id: scene.id))
    }

    private func download(_ scene: NowaySceneDTO, into directory: URL, movieSession: String?) async throws -> NowayInstalledScene {
        if scene.format == "mp4-v1" {
            return try await downloadMovie(scene, into: directory, session: movieSession)
        }
        guard let manifestURL = NowayAPIConfiguration.resolve(scene.manifestURL, against: baseURL) else {
            throw NowayAPIError.invalidBaseURL(scene.manifestURL)
        }
        let manifestData = try await fetchData(manifestURL)
        let manifestName = scene.format == "splat-video-v1" ? "sequence.json" : "manifest.json"
        try manifestData.write(to: directory.appendingPathComponent(manifestName))
        // Referenced media lives next to the manifest, not under its filename.
        let mediaBase = manifestURL.deletingLastPathComponent()

        if scene.format == "splat-video-v1" {
            try await downloadSplat(manifestData, mediaBase: mediaBase, directory: directory)
        } else if scene.format == "depth-video-v1" {
            try await downloadDepth(manifestData, mediaBase: mediaBase, directory: directory)
        } else {
            throw NowayAPIError.invalidData("Unsupported scene format \(scene.format).")
        }

        if let cover = scene.coverURL,
           let coverURL = NowayAPIConfiguration.resolve(cover, against: baseURL) {
            let name = "cover." + (coverURL.pathExtension.isEmpty ? "jpg" : coverURL.pathExtension)
            try await downloader.download(from: coverURL, to: directory.appendingPathComponent(name), trustedBase: baseURL)
        }

        return try validate(scene, directory: directory)
    }

    /// Ordinary passthrough movies are private. Resolve only this job's exact
    /// first-party assets, with one immutable credential for the entire install.
    private func downloadMovie(_ scene: NowaySceneDTO, into directory: URL, session: String?) async throws -> NowayInstalledScene {
        guard let session, !session.isEmpty, case .pinned(let binding?) = downloader.identity,
              binding.scope == storage.privateAccountScope, scene.id.hasPrefix("job-"),
              UUID(uuidString: String(scene.id.dropFirst(4))) != nil else {
            throw NowayAPIError.invalidData("A signed-in session and a valid movie job are required.")
        }
        func resultURL(_ value: String, name: String) throws -> URL {
            guard let url = NowayAPIConfiguration.resolve(value, against: baseURL),
                  NowayUploadOrigin.accepts(method: "GET", endpoint: url, base: baseURL),
                  url.path == "/results/" + String(scene.id.dropFirst(4)) + "/" + name else {
                throw NowayAPIError.invalidData("Unexpected private movie result URL.")
            }
            return url
        }
        let manifestURL = try resultURL(scene.manifestURL, name: "manifest.json")
        let sourceURL = try resultURL(scene.sourceURL, name: "source.mp4")
        try await downloader.identity.requireCurrentBinding()
        var request = URLRequest(url: manifestURL)
        request.setValue("Bearer " + session, forHTTPHeaderField: "Authorization")
        let (data, response) = try await downloader.session.data(for: request, delegate: NowayNoUploadRedirects())
        try NowayAPIClient.validate(response: response, data: data)
        let manifest = try MovieManifest.parse(data)
        try data.write(to: directory.appendingPathComponent("manifest.json"))
        let video = directory.appendingPathComponent(manifest.source)
        try await downloader.download(from: sourceURL, to: video, trustedBase: baseURL,
                                      expectedByteCount: manifest.source_bytes, expectedSHA256: manifest.source_sha256,
                                      privateSession: session)
        let asset = AVURLAsset(url: video)
        guard try await asset.load(.isPlayable),
              try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw NowayAPIError.invalidData("The result contains no playable video.")
        }
        // No sidecars or remote cover: the gallery can derive a poster locally.
        return try validate(scene, directory: directory)
    }

    private func downloadSplat(
        _ data: Data,
        mediaBase: URL,
        directory: URL
    ) async throws {
        let manifest = try JSONDecoder().decode(SplatManifest.self, from: data)
        guard manifest.version == 1, manifest.format == "splat32",
              manifest.coordinateSystem == "opencv", !manifest.frames.isEmpty else {
            throw NowayAPIError.invalidData("The splat sequence manifest is empty or unsupported.")
        }

        var seen = Set<String>()
        for frame in manifest.frames {
            try Self.requireSafe(frame.file)
            guard seen.insert(frame.file).inserted else {
                throw NowayAPIError.invalidData("Duplicate splat frame \(frame.file).")
            }
            guard let url = NowayAPIConfiguration.resolve(frame.file, against: mediaBase) else {
                throw NowayAPIError.invalidBaseURL(frame.file)
            }
            try await downloader.download(
                from: url,
                to: directory.appendingPathComponent(frame.file), trustedBase: baseURL,
                expectedByteCount: frame.bytes,
                expectedSHA256: frame.sha256
            )
        }

        try Self.requireSafe(manifest.video)
        guard let videoURL = NowayAPIConfiguration.resolve(manifest.video, against: mediaBase) else {
            throw NowayAPIError.invalidBaseURL(manifest.video)
        }
        try await downloader.download(from: videoURL, to: directory.appendingPathComponent(manifest.video), trustedBase: baseURL)

        // SplatSequence.load also enforces timing and frame-path safety.
        _ = try SplatSequence.load(from: directory)
    }

    private func downloadDepth(
        _ data: Data,
        mediaBase: URL,
        directory: URL
    ) async throws {
        let manifest = try JSONDecoder().decode(DepthTrackManifest.self, from: data)
        do { try manifest.validate() } catch {
            throw NowayAPIError.invalidData(error.localizedDescription)
        }

        var files: [(name: String, sha: String?)] = [
            (manifest.source, manifest.sourceSHA256),
            (manifest.depth, nil),
        ]
        if manifest.hasBackgroundLayers {
            files.append((manifest.foregroundAlpha ?? "", nil))
            files.append((manifest.background ?? "", nil))
            files.append((manifest.backgroundDepth ?? "", nil))
        }

        for file in files {
            try Self.requireSafe(file.name)
            guard let url = NowayAPIConfiguration.resolve(file.name, against: mediaBase) else {
                throw NowayAPIError.invalidBaseURL(file.name)
            }
            try await downloader.download(
                from: url,
                to: directory.appendingPathComponent(file.name), trustedBase: baseURL,
                expectedSHA256: file.sha
            )
        }

        // Every referenced file must now exist before the scene is considered ready.
        let required = [manifest.source, manifest.depth]
            + [manifest.foregroundAlpha, manifest.background, manifest.backgroundDepth].compactMap { $0 }
        for name in required where !FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(name).path
        ) {
            throw NowayAPIError.missingFile(name)
        }
    }

    private func fetchData(_ url: URL) async throws -> Data {
        let request = try await NowayAPIClient.scoped(URLRequest(url: url), base: baseURL, identity: downloader.identity)
        let (data, response) = try await downloader.session.data(for: request, delegate:
            request.value(forHTTPHeaderField: "Authorization") == nil ? nil : NowayNoUploadRedirects())
        try NowayAPIClient.validate(response: response, data: data)
        return data
    }

    private func validate(_ scene: NowaySceneDTO, directory: URL) throws -> NowayInstalledScene {
        let cover = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ))?.first { $0.deletingPathExtension().lastPathComponent == "cover" }

        if scene.format == "splat-video-v1" {
            let sequence = try SplatSequence.load(from: directory)
            guard FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(sequence.video).path
            ) else {
                throw NowayAPIError.missingFile(sequence.video)
            }
            for frame in sequence.frames where !FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(frame.file).path
            ) {
                throw NowayAPIError.missingFile(frame.file)
            }
            return NowayInstalledScene(
                scene: scene, directory: directory,
                coverFilename: cover?.lastPathComponent,
                videoFilename: sequence.video,
                kind: .splat(video: sequence.video, clipNumber: Self.stableClipNumber(scene.id))
            )
        }

        if scene.format == "mp4-v1" {
            let manifest = try MovieManifest.parse(Data(contentsOf: directory.appendingPathComponent("manifest.json")))
            let file = directory.appendingPathComponent(manifest.source)
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, info.fileSize == manifest.source_bytes else {
                throw NowayAPIError.invalidData("The installed movie is incomplete.")
            }
            return NowayInstalledScene(scene: scene, directory: directory, coverFilename: nil,
                                       videoFilename: manifest.source, kind: .movie)
        }
        guard scene.format == "depth-video-v1" else {
            throw NowayAPIError.invalidData("Unsupported scene format \(scene.format).")
        }
        let manifest = try DepthTrackManifest.load(from: directory.appendingPathComponent("manifest.json"))
        do { try manifest.validate() } catch {
            throw NowayAPIError.invalidData(error.localizedDescription)
        }
        let required = [manifest.source, manifest.depth]
            + [manifest.foregroundAlpha, manifest.background, manifest.backgroundDepth].compactMap { $0 }
        for name in required where !FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(name).path
        ) {
            throw NowayAPIError.missingFile(name)
        }
        return NowayInstalledScene(
            scene: scene, directory: directory,
            coverFilename: cover?.lastPathComponent,
            videoFilename: manifest.source,
            kind: .depth(manifest)
        )
    }

    private static func requireSafe(_ name: String) throws {
        guard NowayProcessingStorage.isSafeRelativeName(name) else {
            throw NowayAPIError.unsafeFilename(name)
        }
    }

    /// A deterministic number that cannot collide with the bundled sample ids
    /// (1...5) that `SplatVideoPlayer` uses for its depth-track lookup.
    static func stableClipNumber(_ id: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return 900_000_000 + Int(hash % 100_000_000)
    }
}

@MainActor
extension NowayInstalledScene {
    /// Builds the app's playable types. Called on the main actor because
    /// `DepthVideoAsset` and `FeedClip` are app UI value types.
    func readyAssets() -> NowayReadyAssets {
        let cover = coverFilename.map { directory.appendingPathComponent($0) }
        switch kind {
        case .splat(let video, let clipNumber):
            let videoURL = directory.appendingPathComponent(video)
            return NowayReadyAssets(
                scene: scene, directory: directory, coverURL: cover,
                videoURL: videoURL,
                splat: FeedClip(
                    id: scene.id, number: clipNumber,
                    video: videoURL, spatialDirectory: directory
                ),
                depth: nil
            )
        case .movie:
            return NowayReadyAssets(scene: scene, directory: directory, coverURL: cover,
                                    videoURL: directory.appendingPathComponent(videoFilename), splat: nil, depth: nil)
        case .depth(let manifest):
            let source = directory.appendingPathComponent(manifest.source)
            return NowayReadyAssets(
                scene: scene, directory: directory, coverURL: cover,
                videoURL: source,
                splat: nil,
                depth: DepthVideoAsset(
                    id: scene.id, title: manifest.title,
                    directory: directory, sourceURL: source, manifest: manifest
                )
            )
        }
    }
}

/// Ordinary MP4s carry no depth/splat sidecars. Reject ambiguous or incomplete manifests.
private struct MovieManifest: Decodable {
    let version: Int
    let format, source, source_sha256: String
    let source_bytes: Int

    static func parse(_ data: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.version == 1, value.format == "mp4-v1", value.source == "source.mp4",
              value.source_bytes > 0, value.source_sha256.utf8.count == 64,
              value.source_sha256.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw NowayAPIError.invalidData("Invalid MP4 result manifest.")
        }
        return value
    }
}

/// The subset of `sequence.json` needed to download and verify frames.
private struct SplatManifest: Decodable {
    struct Frame: Decodable {
        let file: String
        let bytes: Int?
        let sha256: String?
    }
    let version: Int
    let format: String
    let coordinateSystem: String
    let video: String
    let frames: [Frame]
}
#endif
