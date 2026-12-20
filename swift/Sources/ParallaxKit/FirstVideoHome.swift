import Foundation

/// A device-local invitation, independent of signed-in or guest identity. Demo
/// clips and other people's feed entries are browseable, not proof of a capture.
public enum FirstVideoHome: Equatable, Sendable {
    case restoring, invitation, savedOnDevice, processing, needsAttention, empty, library

    public static func resolve(restored: Bool, canReadRecordings: Bool,
                               hasOwnScene: Bool, hasUnfinishedJob: Bool, needsAttention: Bool = false,
                               hasJobHistory: Bool, hasSavedCapture: Bool, knownDraft: Bool = false,
                               skipped: Bool, hasBrowseableContent: Bool) -> Self {
        guard restored else { return .restoring }
        // A clip whose own submission never succeeded remains actionable,
        // even if an earlier, unrelated upload already finished.
        if knownDraft && hasSavedCapture { return .savedOnDevice }
        if hasOwnScene { return .library }
        if hasUnfinishedJob { return .processing }
        if needsAttention { return .needsAttention }
        // Never invite a second submission of a source that already has a job.
        if hasSavedCapture && !hasJobHistory { return .savedOnDevice }
        // Missing access is not evidence that the person's library is empty.
        guard canReadRecordings else { return .library }
        if !hasJobHistory && !skipped { return .invitation }
        return hasBrowseableContent ? .library : .empty
    }

    /// Check only the recorder's own top-level filenames, never media payloads.
    /// nil means no capture; thrown errors mean inventory was unreadable.
    public static func latestSavedCapture(in directory: URL) throws -> URL? {
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        let candidates = contents.filter {
            $0.lastPathComponent.range(of: #"^clip-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}(?:-[0-9]+)?\.mov$"#,
                                       options: .regularExpression) != nil
        }.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
        for file in candidates {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { return file }
        }
        return nil
    }
}
