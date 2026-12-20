#if os(iOS)
import Foundation

/// On-disk layout for downloaded scenes and persisted jobs.
///
/// ```
/// Application Support/Noway/Scenes/<id>/        finished scene directory
/// Application Support/Noway/Scenes/<id>/cover.<ext>
/// Application Support/Noway/Staging/<id>-<uuid>/ temporary download directory
/// Application Support/Noway/jobs.json            persisted jobs
/// Application Support/Noway/scenes.json          persisted scenes
/// ```
struct NowayProcessingStorage: Sendable {
    let root: URL
    private(set) var privateAccountScope: String?

    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let base = (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? FileManager.default.temporaryDirectory
            self.root = base
                .appendingPathComponent("Noway", isDirectory: true)
        }
    }

    /// Existing unscoped files are neither imported nor removed. Only the
    /// authenticated server's opaque, validated account scope can name a library.
    func forAccount(_ binding: NowayResultBinding) -> Self {
        var storage = Self(root: root.appendingPathComponent("Accounts", isDirectory: true)
                           .appendingPathComponent(binding.scope, isDirectory: true)
                           .appendingPathComponent("Processing", isDirectory: true))
        storage.privateAccountScope = binding.scope
        return storage
    }

    // Recordings follow the same verified scope as downloaded scenes. Legacy
    // top-level Documents clips stay intact and are never silently claimed.
    var recordingsDirectory: URL? {
        guard privateAccountScope != nil else { return nil }
        return root.appendingPathComponent("Recordings", isDirectory: true)
    }

    func containsRecording(_ url: URL) -> Bool {
        guard let dir = recordingsDirectory,
              url.isFileURL, url.pathExtension.lowercased() == "mov",
              url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return false }
        return url.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL
            == dir.resolvingSymlinksInPath().standardizedFileURL
    }

    var scenesDirectory: URL { root.appendingPathComponent("Scenes", isDirectory: true) }
    var stagingDirectory: URL { root.appendingPathComponent("Staging", isDirectory: true) }
    var jobsFile: URL { root.appendingPathComponent("jobs.json") }
    var scenesFile: URL { root.appendingPathComponent("scenes.json") }

    func sceneDirectory(id: String) -> URL {
        scenesDirectory.appendingPathComponent(Self.safeComponent(id), isDirectory: true)
    }

    func makeStagingDirectory(id: String) throws -> URL {
        let url = stagingDirectory
            .appendingPathComponent("\(Self.safeComponent(id))-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Atomically installs a validated staging directory.
    ///
    /// A finalized scene is immutable: if one already exists, the staging
    /// directory is discarded instead of replacing it, so a second concurrent
    /// commit cannot invalidate URLs another reader (gallery, player) holds.
    /// Other staging directories for the same id may belong to an install
    /// still in flight, so they are not swept here; crash leftovers are
    /// removed at launch.
    func commit(_ staging: URL, for id: String) throws {
        let destination = sceneDirectory(id: id)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: scenesDirectory, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destination.path) {
            try? fileManager.removeItem(at: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
    }

    func removeScene(id: String) {
        try? FileManager.default.removeItem(at: sceneDirectory(id: id))
    }

    func existingSceneIDs() -> Set<String> {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: scenesDirectory, includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
        return Set(entries.compactMap { url in
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return isDirectory ? url.lastPathComponent : nil
        })
    }

    // MARK: - Codable persistence

    func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.noway().decode(type, from: data)
    }

    func save<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let data = try JSONEncoder.noway().encode(value)
        try data.write(to: url, options: .atomic)
    }

    /// Rejects path components that could escape the scenes directory.
    static func safeComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(value.unicodeScalars.filter { allowed.contains($0) })
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return UUID().uuidString
        }
        return cleaned
    }

    /// A manifest filename is safe only when it is a single relative component.
    static func isSafeRelativeName(_ value: String) -> Bool {
        !value.isEmpty
            && value != "." && value != ".."
            && !value.contains("/") && !value.contains("\\")
            && !value.contains(":")
            && !value.unicodeScalars.contains { $0.value < 0x20 }
    }
}
#endif
