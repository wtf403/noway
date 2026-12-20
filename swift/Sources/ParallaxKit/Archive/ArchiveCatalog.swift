import Foundation

/// One memory in the private archive.
///
/// This is a description of content that is already on the device. It carries no
/// upload target and no account: the archive is local-first, and a catalog only
/// ever reads.
public struct ArchiveEntry: Identifiable, Hashable, Sendable {

    /// How the entry is illustrated in the gallery.
    public enum Cover: Hashable, Sendable {
        /// An SF Symbol, drawn over a generated gradient.
        case symbol(String)
        /// An image shipped in the app bundle.
        case asset(String)
    }

    /// Where the playable clip lives.
    public enum ClipSource: Hashable, Sendable {
        /// A resource in the main app bundle, for example `Hummingbird.mov`.
        case bundled(resource: String, fileExtension: String)
        /// A file already inside the app's private container.
        case file(URL)

        /// The clip's URL when it is actually present, otherwise nil.
        ///
        /// Resolution never copies or downloads anything: a missing clip is a
        /// missing clip, not a reason to fetch one.
        public func localURL(in bundle: Bundle = .main, fileManager: FileManager = .default) -> URL? {
            switch self {
            case .bundled(let resource, let fileExtension):
                return bundle.url(forResource: resource, withExtension: fileExtension)
            case .file(let url):
                return fileManager.fileExists(atPath: url.path) ? url : nil
            }
        }
    }

    /// Stable identifier, unique within the archive.
    public let id: String
    public let title: String
    /// When the moment was captured, in the viewer's calendar sense.
    public let capturedAt: Date
    public let summary: String
    public let place: String?
    public let cover: Cover
    public let clip: ClipSource

    public init(
        id: String,
        title: String,
        capturedAt: Date,
        summary: String,
        place: String? = nil,
        cover: Cover,
        clip: ClipSource
    ) {
        self.id = id
        self.title = title
        self.capturedAt = capturedAt
        self.summary = summary
        self.place = place
        self.cover = cover
        self.clip = clip
    }
}

/// A read-only source of archive entries.
///
/// The protocol is deliberately the whole contract: a local store, a bundled
/// fixture and a future read-only API all look the same to the gallery. An
/// implementation must never upload content or mutate the archive on read.
public protocol ArchiveCatalog: Sendable {
    func load() async throws -> [ArchiveEntry]
}

/// A fixed in-memory catalog, used for previews, tests and the sample gallery.
public struct SampleCatalog: ArchiveCatalog {
    public let items: [ArchiveEntry]

    public init(items: [ArchiveEntry]) {
        self.items = items
    }

    public func load() async throws -> [ArchiveEntry] {
        items
    }

    /// A small synthetic archive, relative to a reference day.
    ///
    /// One entry is dated exactly one year before `today`, so the "On This Day"
    /// section has something to show on any day. The fixture is deterministic for
    /// a given `today` and calendar, and points at a clip that ships with the app.
    public static func syntheticEntries(
        today: Date = .now,
        calendar: Calendar = .current
    ) -> [ArchiveEntry] {
        func shifted(_ component: Calendar.Component, _ value: Int) -> Date {
            calendar.date(byAdding: component, value: value, to: today) ?? today
        }

        let clip = ArchiveEntry.ClipSource.bundled(resource: "Hummingbird", fileExtension: "mov")
        return [
            ArchiveEntry(
                id: "sample-lake-dusk",
                title: "Lake at dusk",
                capturedAt: shifted(.year, -1),
                summary: "A quiet evening; the last light on the water.",
                place: "Lake shore",
                cover: .symbol("water.waves"),
                clip: clip
            ),
            ArchiveEntry(
                id: "sample-forest-walk",
                title: "Forest walk",
                capturedAt: shifted(.month, -2),
                summary: "Cool air under the trees, five seconds of it.",
                place: "Ridge trail",
                cover: .symbol("tree.fill"),
                clip: clip
            ),
            ArchiveEntry(
                id: "sample-ridge-overlook",
                title: "Ridge overlook",
                capturedAt: shifted(.year, -3),
                summary: "The view that made the trip worth it.",
                place: "North ridge",
                cover: .symbol("mountain.2.fill"),
                clip: clip
            ),
        ]
    }
}

/// Queries over an archive: the "On This Day" selection and month sections.
public struct ArchiveIndex: Sendable, Equatable {

    /// Entries of one calendar month, newest month first.
    public struct MonthSection: Identifiable, Sendable, Equatable {
        /// The first day of the month, used as the identity.
        public let month: Date
        public let entries: [ArchiveEntry]

        public var id: Date { month }

        public init(month: Date, entries: [ArchiveEntry]) {
            self.month = month
            self.entries = entries
        }
    }

    /// Entries sorted newest first.
    public let entries: [ArchiveEntry]

    public init(entries: [ArchiveEntry]) {
        self.entries = entries.sorted { $0.capturedAt > $1.capturedAt }
    }

    /// Memories captured on the same month and day in an earlier year.
    ///
    /// Same-year entries are excluded: "On This Day" means looking back, not
    /// repeating today's archive. A reference on 29 February simply matches
    /// nothing on non-leap years.
    public func onThisDay(reference: Date, calendar: Calendar = .current) -> [ArchiveEntry] {
        let today = calendar.dateComponents([.year, .month, .day], from: reference)
        guard let referenceYear = today.year else { return [] }
        return entries.filter { entry in
            let captured = calendar.dateComponents([.year, .month, .day], from: entry.capturedAt)
            return captured.month == today.month
                && captured.day == today.day
                && (captured.year ?? referenceYear) < referenceYear
        }
    }

    /// Entries grouped by calendar month, newest month first.
    public func monthSections(calendar: Calendar = .current) -> [MonthSection] {
        var buckets: [Date: [ArchiveEntry]] = [:]
        for entry in entries {
            let components = calendar.dateComponents([.year, .month], from: entry.capturedAt)
            guard let month = calendar.date(from: components) else { continue }
            buckets[month, default: []].append(entry)
        }
        return buckets.keys.sorted(by: >).map { month in
            MonthSection(month: month, entries: buckets[month] ?? [])
        }
    }
}
