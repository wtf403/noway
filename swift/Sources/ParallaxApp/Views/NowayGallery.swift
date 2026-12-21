#if os(iOS)
import AVFoundation
import ARKit
import CoreLocation
import SwiftUI
import UIKit
import ParallaxKit
#if DEBUG
import OSLog
#endif

/// Metadata the conversion server returns with a processed clip. The
/// caption is kept for future use and is not displayed in the gallery.
struct NowayServerMetadata: Codable, Equatable, Sendable {
    var city: String
    var caption: String
    var capturedAt: Date
}

/// What a scene shows, used to name the bundled samples honestly. Only
/// verified content is listed: anything else gets no city rather than a
/// made-up one.
private enum NowaySceneSubject {
    static let known: [String: String] = [
        "1": "Garden",
        "2": "Paris",
        "3": "Deer Park",
        "5": "Amsterdam",
    ]

    /// Matches a bundled sample by its clip number.
    static func city(forSample number: String) -> String? {
        known[number]
    }
}

struct NowayMemory: Identifiable, Sendable {
    var id: URL { video }
    let video: URL
    let cover: URL?
    let date: Date
    var originalCapturedAt: Date? = nil
    var captureDate: Date? { isSample ? date : originalCapturedAt }
    let depth: DepthVideoAsset?
    var splat: FeedClip? = nil
    var city = ""
    var recordedLocation: NowayCoordinate?
    /// Who made the scene on the processing server: this device or someone
    /// else. Empty for bundled samples and legacy scenes.
    var owner = ""
    /// True for the bundled demo clips shipped with the app.
    var isSample = false
    /// True when a processing service produced the scene as a mock.
    var isMock = false
    /// True when the server marked the result mock, even for a private
    /// passthrough movie that is otherwise shown as the person's own clip.
    var isMockResult = false
    var isPrivatePassthrough = false
    /// Stable identity for favorites, set by the initializers.
    var key = ""
    /// Written by the conversion server once the clip is processed. Empty
    /// until then, and never shown in the gallery.
    var caption = ""
    var number: String { depth?.id ?? splat?.id ?? video.deletingPathExtension().lastPathComponent }
    /// The place shown on the video, or "Unknown" when none is known, so a
    /// clip never claims a location it does not have.
    var locationLabel: String { city.isEmpty ? NowayLocalized("Unknown") : city }
    /// Key for favorites: the scene's own identity, never a bare
    /// sample number that different scenes can share.
    var stableKey: String { key.isEmpty ? video.absoluteString : key }
    /// True when this device made the clip. Samples are demos, not the
    /// person's own work, so they never count as mine.
    var isMineOnThisDevice: Bool {
        !isSample && (isPrivatePassthrough || owner.isEmpty || owner == NowayPreferences.clientID)
    }
    /// Width over height of the scene's own frames, when the manifest knows it.
    /// Nil for a plain movie, whose track is read asynchronously instead.
    var knownAspectRatio: CGFloat? {
        if let depth { return CGFloat(depth.width) / CGFloat(max(1, depth.height)) }
        if let splat, let directory = splat.spatialDirectory,
           let sequence = try? SplatSequence.load(from: directory) {
            return CGFloat(sequence.width) / CGFloat(max(1, sequence.height))
        }
        return nil
    }
    /// The old, collision-prone key written by earlier builds.
    var legacyKey: String { "sample/" + number + ".mp4" }
    var title: String {
        if let title = depth?.title, Int(title) == nil { return title }
        if depth == nil && splat == nil { return number.replacingOccurrences(of: "-", with: " ").capitalized }
        return String(format: NowayLocalized("Scene %@"), number)
    }

    /// Location labels for explicit development previews, never the real library.
    private static func knownCity(for url: URL, sample number: String? = nil) -> String? {
        if let number, let known = NowaySceneSubject.city(forSample: number) { return known }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        return previewCities.first(where: { stem.contains($0.key) })?.value
    }

    private static let previewCities: [(key: String, value: String)] = [
        ("warsaw", "Warsaw"), ("glass", "Shanghai"), ("skyline", "New York"), ("lake", "Zurich"),
        ("travel", "Lisbon"), ("mountain-shore", "Interlaken"), ("subway", "New York"),
        ("coastal", "Amalfi"), ("candle", "Copenhagen"),
    ]

    /// Bundled samples are dated in groups of three across recent months, so
    /// the gallery shows several month sections: three clips share a month,
    /// then the next three step back one month.
    static func sampleDate(_ index: Int, today: Date, calendar: Calendar) -> Date {
        let month = calendar.date(byAdding: .month, value: -(index / 3), to: today) ?? today
        return calendar.date(byAdding: .day, value: -(index % 3), to: month) ?? month
    }

    static let bundledLibrary = Task.detached(priority: .userInitiated) { library() }

    private static func library() -> [Self] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        var memories = DepthVideoAsset.load().enumerated().map { index, asset in
            Self(video: asset.sourceURL,
                 cover: Bundle.main.url(forResource: "color", withExtension: "png", subdirectory: "FirstFrames/\(asset.id)"),
                 date: Self.sampleDate(index, today: today, calendar: calendar),
                 depth: asset, city: Self.knownCity(for: asset.sourceURL, sample: asset.id) ?? "",
                 isSample: true, key: "sample:depth:\(asset.id)")
        }
        if let root = Bundle.main.resourceURL {
            let feedRoot = root.appendingPathComponent("FeedVideos")
            if let entries = try? FileManager.default.contentsOfDirectory(
                at: feedRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) {
                var videos: [(url: URL, sample: String?)] = []
                for url in entries where ["1.mp4", "2.mp4", "3.mp4", "5.mp4"].contains(url.lastPathComponent) {
                    let number = Int(url.deletingPathExtension().lastPathComponent)
                    if let number, memories.contains(where: { $0.number == String(number) }) {
                        continue
                    }
                    videos.append((url, number.map(String.init)))
                }
                videos.sort { $0.url.lastPathComponent < $1.url.lastPathComponent }
                for video in videos {
                    memories.append(Self(video: video.url,
                        cover: nil,
                        date: Self.sampleDate(memories.count, today: today, calendar: calendar),
                        depth: nil,
                        city: Self.knownCity(for: video.url, sample: video.sample) ?? "",
                        isSample: true,
                        key: "sample:video:" + video.url.deletingPathExtension().lastPathComponent))
                }
            }
        }
        return memories
    }
}

private actor NowayVideoLocationCache {
    static let shared = NowayVideoLocationCache()

    private struct Entry {
        let version: FileVersion
        let location: NowayCoordinate?
    }

    private struct FileVersion: Equatable {
        let modifiedAt: Date?
        let fileSize: Int?
        let inode: UInt64?
    }

    private var entries: [URL: Entry] = [:]

    func locations(for urls: [URL]) async -> [URL: NowayCoordinate] {
        var locations: [URL: NowayCoordinate] = [:]
        for url in urls {
            guard !Task.isCancelled else { break }
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let version = FileVersion(modifiedAt: attributes[.modificationDate] as? Date,
                                          fileSize: attributes[.size] as? Int,
                                          inode: attributes[.systemFileNumber] as? UInt64)
                if let entry = entries[url], entry.version == version {
                    locations[url] = entry.location
                    continue
                }
                let location = try await Self.loadLocation(from: url)
                entries[url] = Entry(version: version, location: location)
                locations[url] = location
            } catch {
                // Cache successful reads, including movies without a location.
                // A failed read can be retried on the next catalog load.
                continue
            }
        }
        return locations
    }

    private static func loadLocation(from url: URL) async throws -> NowayCoordinate? {
        let metadata = try await AVURLAsset(url: url).load(.metadata)
        guard let item = metadata.first(where: { $0.commonKey == .commonKeyLocation }),
              let data = try await item.load(.dataValue),
              let marker = String(data: data, encoding: .isoLatin1),
              let latitudeText = marker.split(separator: "lat=").dropFirst().first?.split(separator: "+").first,
              let longitudeText = marker.split(separator: "lon=").dropFirst().first?.split(separator: "+").first,
              let latitude = Double(latitudeText), let longitude = Double(longitudeText)
        else { return nil }
        return NowayCoordinate(CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
    }
}

extension NowayMemory {
    init(processed scene: NowayProcessedScene) {
        video = scene.videoURL
        cover = scene.coverURL
        date = scene.capturedAt
        originalCapturedAt = scene.originalCapturedAt
        depth = scene.depth
        splat = scene.splat
        city = scene.city
        isPrivatePassthrough = scene.isPrivatePassthrough
        isMock = scene.isMock && !scene.isPrivatePassthrough
        isMockResult = scene.isMock
        caption = scene.caption
        key = scene.stableKey
        owner = scene.owner
    }
}

extension Array where Element == NowayMemory {
    /// Every other memory for a two-column masonry, by position.
    func column(_ index: Int) -> [NowayMemory] {
        enumerated().filter { $0.offset % 2 == index }.map(\.element)
    }
}

struct NowayGallery: View {
    private enum Screen {
        case gallery, map, settings
    }

    var onSignOut: () -> Void = {}
    @AppStorage("noway.favorites") private var favoriteData = Data()
    @AppStorage(NowayCityOverrides.key) private var cityOverrideData = Data()
    @State private var sampleMemories: [NowayMemory] = []
    @State private var hasLoadedLibrary = false
    @State private var canReadLocalRecordings = false
    @State private var latestLocalCapture: URL?
    @State private var unsubmittedCaptureName = ""

    private func setDraftName(_ name: String) {
        guard let key = store.privateDraftKey else { return }
        unsubmittedCaptureName = name
        UserDefaults.standard.set(name, forKey: key)
    }
    @AppStorage("noway.first-video-intro-skipped") private var skippedFirstVideo = false
    @State private var recordedLocations: [URL: NowayCoordinate] = [:]
    @State private var store = NowayProcessingStore.shared
    @State private var navigationRequest = NowayNavigationRequest.shared
    @State private var featured: URL?
    @State private var opened: NowayMemory?
    @State private var mapOpenedMemoryID: URL?
    /// True while a covering screen (the viewer, camera, ...) is dismissing and
    /// its animation is still running over the gallery. The gallery's scroll
    /// stays under that animation, so a scroll started mid-way makes the
    /// content chase the returning card and jump up and down. It is locked
    /// until the cover reports that it has finished.
    @State private var coverDismissing = false
    /// Shared between the map card and the viewer so the card zooms into the
    /// feed instead of cutting to it.
    @State private var savedClip: SavedClip?
    /// A clip removed from a grid card's menu, waiting for confirmation.
    @State private var contextRemoval: RemovalTarget?
    /// A finished recording waiting for the recorder cover to dismiss before
    /// its confirmation sheet is presented.
    @State private var pendingSavedClip: SavedClip?
    @State private var showProcessing = false
    /// The newest finished scene, offered for sharing once processing ends.
    @State private var shareAfterProcessing: NowayMemory?
    /// The clip to open once the finished-clip sheet has dismissed.
    @State private var openAfterProcessing: NowayMemory?
    /// The last completion already handled, so one finish is offered once.
    @State private var handledCompletion: String?
    @State private var camera = false
    @State private var onboarding = NowayOnboardingStore.shared
    @State private var onboardingScene = NowayOnboardingSceneCache.shared
    /// Prepares the camera while the bottom pull reveals it, so opening does
    /// not start from a cold session. Recording still starts in the recorder.
    @State private var cameraPrewarm: ClipRecorderModel?
    /// Keeps the position warm while the camera is open, so the place screen
    /// that follows opens on a known spot instead of spinning for a cold fix.
    @State private var placementLocation = NowayUserLocation()
    /// Whether the finger-tracked bottom pull is running, and the screen
    /// height the commit threshold is measured against.
    @Environment(\.scenePhase) private var homeScenePhase
    @State private var galleryCameraDragActive = false
    @State private var galleryScreenHeight: CGFloat = 0
    @State private var screen = Screen.gallery
    private let nudge = NowayMemoryNudge.shared
    @State private var nudgeEpoch = NowayAppleAccount.shared.privateResultBinding?.epoch
    #if DEBUG
    @State private var didApplyLaunchRoute = false
    #endif
    /// The story the feed is showing, for its paging position.
    @State private var searching = false
    @State private var query = ""
    /// Narrows the month grid to favorited memories.
    @State private var favoritesOnly = false
    /// Drag state drives only scrolling feedback, never opens a memory.
    @State private var heroPress = CarouselPressLock()
    @State private var heroHold = NowayHeroHold()
    /// Horizontal presentation only; vertical touch handling stays in the gallery scroller.
    @State private var heroPage = HeroPageDriver()
    /// Opening is silent. A new settled selection may claim one audible pass.
    @State private var heroAudio = GalleryHeroAudioVisit<URL>()
    @State private var heldPreviewID: URL?
    /// Keep the prior player during a flight; creating the next player on
    /// finger lift competes with the first frames of the card movement.
    @State private var heroPlayingID: URL?
    /// Vertical offset of the main gallery scroll, for the header title's
    /// slide/fade. Buttons in the header never move.
    @State private var headerScroll: CGFloat = 0
    /// Rubber-band distance past the bottom of the main gallery, revealing the
    /// camera while the person pulls.
    @State private var galleryBottomPull: CGFloat = 0
    /// Largest bottom pull seen during the current drag: the bounce settles
    /// back to zero before the scroll reports idle, so the peak decides.
    @State private var galleryPeakBottomPull: CGFloat = 0
    /// A drag must start the scroll before the bottom pull opens the camera.
    @State private var galleryDragging = false
    /// Bottom overscroll where the current drag began. Short content already
    /// sits past the bottom without being pulled, so only growth beyond this
    /// point counts as a pull.
    @State private var galleryPullStart: CGFloat = 0
    /// Latest bottom overscroll, remembered so a drag can start from it.
    @State private var lastBottomOverscroll: CGFloat = 0
    /// Re-arms only after the scroll leaves the bottom, so dismissing the
    /// camera does not immediately reopen it.
    @State private var galleryBottomArmed = true
    /// Whether the pull crossed the commit threshold during this drag.
    @State private var galleryCommitAnnounced = false
    /// The tested threshold logic behind the pull (see `CameraPullDecision`).
    @State private var galleryCameraPull = CameraPullDecision(screenHeight: 0)
    @State private var gallerySyncTouchActive = false
    @State private var lastGallerySync = Date.distantPast
    /// What the main scroll last reported, so the pull can tell whether the
    /// gallery is already at its end.
    @State private var galleryContentHeight: CGFloat = 0
    @State private var galleryViewportHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Developer setting: show the bundled sample clips in the gallery.
    @AppStorage(NowayPreferences.Key.loadMockVideos) private var loadMockVideos = false
    @FocusState private var searchFocused: Bool

    init(onSignOut: @escaping () -> Void = {}) {
        self.onSignOut = onSignOut
    }

    private var videoURLs: [URL] {
        var seen = Set<URL>()
        return (sampleMemories.map(\.video) + store.myScenes.map(\.videoURL))
            .filter { seen.insert($0).inserted }
    }

    /// The real library is owned results only. Bundled scenes are available
    /// only in the explicit DEBUG preview entry point.
    private var memories: [NowayMemory] {
        let overrides = NowayCityOverrides.decode(cityOverrideData)
        return (sampleMemories.filter { NowaySampleArchive.shared.entries[$0.stableKey] == nil }
                + store.myScenes.map(NowayMemory.init(processed:))).map { memory in
            var updated = memory
            updated.recordedLocation = recordedLocations[memory.video]
            if let city = overrides[memory.stableKey] {
                updated.city = city
            } else if updated.city.isEmpty, let place = updated.recordedLocation {
                updated.city = NowayCityCatalogue.nearest(latitude: place.latitude, longitude: place.longitude) ?? ""
            }
            return updated
        }
    }

    private var displayedMemories: [NowayMemory] {
        if screen == .map { return memories }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? carouselMemories : memories.filter { matches($0, term: term) }
    }

    /// What the month grid lists: the same cards as the screen, narrowed to
    /// favorites when the filter is on. The hero carousel keeps every card.
    private var gridMemories: [NowayMemory] {
        favoritesOnly ? displayedMemories.filter { favorites.contains($0.stableKey) } : displayedMemories
    }

    /// Every scene the gallery can show: this device's memories.
    private var carouselMemories: [NowayMemory] {
        memories
    }

    /// True when a memory's date, city or title contains the search term.
    private func matches(_ memory: NowayMemory, term: String) -> Bool {
        return [memory.captureDate?.formatted(date: .long, time: .omitted) ?? "",
                memory.city, memory.title]
            .contains { $0.localizedStandardContains(term) }
    }

    /// What search lists: every video by default, narrowed to the current
    /// screen's cards and then to the query.
    private var searchMemories: [NowayMemory] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [NowayMemory]
        if screen == .gallery {
            base = carouselMemories
        } else {
            base = memories
        }
        guard !term.isEmpty else { return base }
        return base.filter { matches($0, term: term) }
    }

    private var favorites: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: favoriteData)) ?? []
    }

    /// The viewer pages through the current screen's list when the opened card
    /// is part of it, and through every memory otherwise.
    private func viewerMemories(opened memory: NowayMemory) -> [NowayMemory] {
        let shown = gridMemories
        return shown.contains(where: { $0.id == memory.id }) ? shown : memories
    }

    private func toggleFavorite(_ memory: NowayMemory) {
        var updated = favorites
        let key = memory.stableKey
        if !updated.insert(key).inserted { updated.remove(key) }
        if let encoded = try? JSONEncoder().encode(updated) { favoriteData = encoded }
    }

    private var onboardingResultKey: String? {
        guard onboarding.awaitsResultHint, let jobID = onboarding.jobID,
              let job = store.jobs.first(where: { $0.id == jobID }), job.isReady,
              let scene = store.myScenes.first(where: { $0.id == job.sceneID }) else { return nil }
        return scene.stableKey
    }

    private var finishingGuideTarget: GuideTarget? {
        guard screen == .gallery, !searching, presentationState.isEmpty else { return nil }
        if onboardingResultKey != nil { return .result }
        if onboarding.showsProcessingHint { return .processing }
        return nil
    }

    /// Offers to share a scene that just finished processing in this session.
    /// Scenes restored at launch are not re-offered.
    private func offerShareForCompletion() {
        guard let id = store.lastCompletedSceneID, id != handledCompletion,
              let scene = store.scenes.first(where: { $0.id == id }) else { return }
        handledCompletion = id
        if onboarding.awaitsResultHint,
           store.jobs.contains(where: { $0.id == onboarding.jobID && $0.sceneID == id }) { return }
        shareAfterProcessing = NowayMemory(processed: scene)
    }

    /// Keep favorites for genuine MP4 results labeled mock by older servers.
    /// Debug samples also retain their historical compatibility aliases.
    private func migrateLegacyKeys() {
        var mapping: [String: String] = [:]
        for memory in memories {
            if memory.isSample { mapping[memory.legacyKey] = memory.stableKey }
            if memory.isPrivatePassthrough { mapping["mock:" + memory.stableKey] = memory.stableKey }
        }
        guard !mapping.isEmpty else { return }
        if !favoriteData.isEmpty,
           let stored = try? JSONDecoder().decode(Set<String>.self, from: favoriteData) {
            let migrated = Set(stored.map { mapping[$0] ?? $0 })
            if migrated != stored, let encoded = try? JSONEncoder().encode(migrated) {
                favoriteData = encoded
            }
        }
    }

    private var featuredMemory: NowayMemory? {
        // Do not label or play a guessed fallback while the selection is unresolved.
        guard let featured else { return nil }
        return carouselMemories.first { $0.id == featured }
    }

    private var anniversary: NowayMemory? {
        let calendar = Calendar.current
        let today = calendar.dateComponents([.year, .month, .day], from: .now)
        return memories
            .filter {
                guard let capturedAt = $0.captureDate else { return false }
                let date = calendar.dateComponents([.year, .month, .day], from: capturedAt)
                return date.year != today.year && date.month == today.month && date.day == today.day
            }
            .min {
                guard let first = $0.captureDate, let second = $1.captureDate else { return false }
                return first < second
            }
    }

    /// "On this day" card, only when a memory really shares today's month/day
    /// from an earlier year. Nothing is shown otherwise.
    @ViewBuilder
    private var anniversarySection: some View {
        if let memory = anniversary, let captureDate = memory.captureDate {
            let years = Calendar.current.dateComponents([.year], from: captureDate, to: .now).year ?? 0
            Button {
                opened = memory
            } label: {
                HStack(spacing: 12) {
                    NowayCover(memory: memory)
                        .nowayTiltParallax(enabled: homeMediaActive)
                        .frame(width: 58, height: 72)
                        .clipShape(.rect(cornerRadius: 14))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        NowayText("On this day")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        years == 1 ? NowayText("One year ago") : NowayText("%d years ago", years)
                            .font(.headline)
                        Text(captureDate, format: .dateTime.month(.wide).day().year())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(NowayMediaPress())
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .padding(.horizontal, 14)
            .accessibilityIdentifier("noway.anniversary")
            .accessibilityLabel(years == 1
                ? String(format: NowayLocalized("On this day, one year ago: %@"), memory.title)
                : String(format: NowayLocalized("On this day, %d years ago: %@"), years, memory.title))
            .accessibilityHint(NowayLocalized("Opens the memory"))
        }
    }

    private var months: [(month: Date?, memories: [NowayMemory])] {
        let groups = Dictionary(grouping: gridMemories) { memory in
            memory.captureDate.map { Calendar.current.dateInterval(of: .month, for: $0)?.start ?? $0 }
        }
        let dated: [(month: Date?, memories: [NowayMemory])] = groups.keys.compactMap { $0 }.sorted(by: >)
            .map { (Optional($0), groups[$0] ?? []) }
        return groups[nil].map { dated + [(nil, $0)] } ?? dated
    }

    /// The gallery hides behind the full-screen map, so it does not build the
    /// masonry there.
    private var visibleMonths: [(month: Date?, memories: [NowayMemory])] {
        guard screen != .map && !searching else { return [] }
        if !favoritesOnly && (firstVideoHome == .restoring || firstVideoHome == .invitation) { return [] }
        return months
    }

    /// One month of the masonry grid, kept out of the view builder so the type
    /// checker does not choke on the nested ForEach.
    private func monthSection(_ month: Date?, memories: [NowayMemory], showsFilter: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                if let month {
                    Text(month.formatted(.dateTime.month(.wide).year()))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    NowayText("Capture date unavailable")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                }
                if showsFilter {
                    Spacer(minLength: 0)
                    favoritesFilter
                }
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach(0..<2) { column in
                    columnStack(memories.column(column))
                }
            }
        }
        .padding(.horizontal, 14)
    }

    /// The favorites toggle sits in the first month's row, styled like the
    /// month title itself.
    private var favoritesFilter: some View {
        Button {
            withAnimation(searchAnimation) { favoritesOnly.toggle() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: favoritesOnly ? "heart.fill" : "heart")
                NowayText("Favorites")
            }
            .font(.headline)
            .contentShape(.rect)
        }
        .buttonStyle(NowayMediaPress())
        .accessibilityIdentifier("noway.filter.favorites")
        .accessibilityLabel(NowayLocalized("Favorites"))
        .accessibilityAddTraits(favoritesOnly ? .isSelected : [])
    }

    private func columnStack(_ memories: [NowayMemory]) -> some View {
        LazyVStack(spacing: 11) {
            ForEach(memories) { memory in
                memoryCard(memory, height: cardHeight(for: memory))
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// The two-column grid used by search results.
    private func resultsGrid(_ items: [NowayMemory]) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(0..<2) { column in
                columnStack(items.column(column))
            }
        }
        .padding(.horizontal, 14)
    }

    /// Search results while the search field is open, on whichever screen.
    /// An empty query lists every video instead of an empty page.
    @ViewBuilder
    private var searchResultsSection: some View {
        let items = searchMemories
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if items.isEmpty && term.isEmpty {
            ContentUnavailableView(NowayLocalized("No videos"), systemImage: "film.stack")
        } else if items.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    NowayText(term.isEmpty ? "All videos" : "Search results")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Text(items.count, format: .number)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .padding(.horizontal, 14)
                resultsGrid(items)
            }
        }
    }

    /// Alternates the masonry heights by the scene's identity, so a scene keeps
    /// its height when filters reorder the grid instead of shifting with position.
    private func cardHeight(for memory: NowayMemory) -> CGFloat {
        let seed = memory.stableKey.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        return [218, 188, 172, 220][seed % 4]
    }

    private var firstVideoHome: FirstVideoHome {
        FirstVideoHome.resolve(
            restored: hasLoadedLibrary, canReadRecordings: canReadLocalRecordings,
            hasOwnScene: store.scenes.contains {
                $0.isMine && (!$0.owner.isEmpty || (!$0.isMock && !$0.id.hasPrefix("sample-")))
            },
            hasUnfinishedJob: store.jobs.contains(where: \.isActive),
            needsAttention: store.jobs.contains(where: \.needsAttention),
            hasJobHistory: !store.jobs.isEmpty,
            hasSavedCapture: latestLocalCapture != nil,
            knownDraft: latestLocalCapture?.lastPathComponent == unsubmittedCaptureName,
            skipped: skippedFirstVideo, hasBrowseableContent: !sampleMemories.isEmpty || store.scenes.contains(where: \.isMine))
    }

    /// Keep the invitation inside Home, not above the whole app: Map, Search,
    /// Preferences, and closing a denied or cancelled recorder remain usable.
    private func firstVideoPanel(for state: FirstVideoHome) -> some View {
        NowayFirstVideoPanel(state: state, onPrimary: {
            if state == .savedOnDevice, let url = latestLocalCapture, store.containsPrivateRecording(url) {
                savedClip = SavedClip(url: url)
            } else {
                camera = true
            }
        }, onSkip: { skippedFirstVideo = true }, allowsSkipping: !onboarding.isActive)
    }

    @ViewBuilder private func galleryLead(size: CGSize) -> some View {
        let state = firstVideoHome
        let libraryState = NowayAppleAccount.shared.privateLibraryState
        let needsVerification = libraryState != .ready && libraryState != .signedOut
        if needsVerification { NowayPrivateLibraryNotice() }
        if state == .restoring {
            ProgressView().accessibilityLabel(NowayLocalized("Loading Noway"))
                .frame(maxWidth: .infinity).padding(.top, 36)
        } else if (state == .invitation || state == .empty) && !favoritesOnly && !needsVerification {
            if store.isLoading {
                ProgressView().accessibilityLabel(NowayLocalized("Loading Noway"))
                    .frame(maxWidth: .infinity).padding(.top, 36)
            } else if store.error != nil, sampleMemories.isEmpty {
                VStack(spacing: 12) {
                    NowayText("Could not load your videos")
                    Button(action: syncWithServer) { NowayText("Retry") }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 36)
            } else {
                firstVideoPanel(for: state)
            }
        } else if state == .processing && months.isEmpty && !favoritesOnly {
            // The first clip is being prepared: say so in the body instead of
            // leaving an empty screen under the running header.
            processingBody
        } else {
            let hasDraft = state == .savedOnDevice && !favoritesOnly
            let hasCarousel = !carouselMemories.isEmpty
            let hasAnniversary = anniversary != nil

            // Sync and processing live in the pinned header, not in the scroll layout.
            VStack(spacing: 0) {
                if hasDraft {
                    firstVideoPanel(for: state)
                        .padding(.bottom, hasCarousel ? 32 : 0)
                }
                if hasCarousel {
                    heroCarousel(in: size)
                        .transition(searchContentTransition)
                }
                if hasAnniversary {
                    anniversarySection.padding(.top, hasCarousel || hasDraft ? 32 : 0)
                }
            }
        }
    }

    /// The waiting state for a first clip: what is happening, its own frame,
    /// and a way to watch something else meanwhile.
    private var processingBody: some View {
        VStack(spacing: 16) {
            Group {
                if let source = processingSource {
                    NowayNoticePoster(source: source)
                        .frame(width: 128, height: 170)
                        .clipShape(.rect(cornerRadius: 24))
                } else {
                    Image(systemName: "film.stack")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityHidden(true)
            NowayText("Preparing your clip")
                .font(.title.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            NowayText("It keeps preparing in the background.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .accessibilityElement(children: .contain)
    }

    private func galleryScroll(size: CGSize) -> some View {
        ScrollView {
            VStack(spacing: 32) {
                if screen == .gallery && !searching {
                    galleryLead(size: size)
                }
                if searching {
                    searchResultsSection
                        .transition(searchContentTransition)
                }
                if screen == .gallery || screen == .map {
                    // Group once per content evaluation, not again in every month.
                    let sections = visibleMonths
                    let firstMonth = sections.first?.month ?? nil
                    ForEach(sections, id: \.month) { group in
                        monthSection(group.month, memories: group.memories,
                                     showsFilter: screen == .gallery && group.month == firstMonth)
                    }
                    if screen == .gallery && !searching && hasLoadedLibrary && favoritesOnly && sections.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Spacer(minLength: 0)
                                favoritesFilter
                            }
                            ContentUnavailableView(NowayLocalized("No favorites yet"), systemImage: "heart")
                        }
                        .padding(.horizontal, 14)
                    }
                }
            }
            .background {
                GalleryTopPullObserver(enabled: gallerySyncEnabled,
                                       onTracking: { gallerySyncTouchActive = $0 },
                                       onCommit: { syncWithServer() })
            }
            .anchorPreference(key: GallerySyncLayoutKey.self, value: .bounds) { [.cards: $0] }
            .padding(.top, 8)
            .padding(.bottom, searching ? 24 : 86)
            .animation(searchAnimation, value: searching)
        }
    }

    private func observedGalleryScroll(size: CGSize) -> some View {
        galleryScroll(size: size)
        .onScrollGeometryChange(for: GalleryScrollMetrics.self) { geometry in
            GalleryScrollMetrics(
                offset: max(0, geometry.contentOffset.y + geometry.contentInsets.top),
                bottomPull: max(0, geometry.contentOffset.y
                    + geometry.containerSize.height
                    - geometry.contentInsets.bottom
                    - geometry.contentSize.height),
                contentHeight: geometry.contentSize.height,
                viewportHeight: geometry.containerSize.height - geometry.contentInsets.bottom)
        } action: { _, metrics in
            headerScroll = metrics.offset
            galleryContentHeight = metrics.contentHeight
            galleryViewportHeight = metrics.viewportHeight
            // The carousel is only visible at the top: once the gallery
            // scrolls it away, its sound stops instead of playing on
            // from an off-screen card.
            if metrics.offset > 24 {
                heroAudio.silence()
                heroHold.cancel()
            }
            lastBottomOverscroll = metrics.bottomPull
            if galleryDragging {
                let pull = max(0, metrics.bottomPull - galleryPullStart)
                // The finger-tracked pull owns the reveal while it runs,
                // so the rubber band only fills in for drags it missed.
                if !galleryCameraDragActive {
                    galleryBottomPull = galleryCanPullToCamera ? pull : 0
                }
                galleryPeakBottomPull = max(galleryPeakBottomPull, pull)
            } else {
                if !galleryCameraDragActive { galleryBottomPull = 0 }
            }
            if metrics.bottomPull < 1 { galleryBottomArmed = true }
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting || phase == .decelerating || phase == .animating { heroHold.cancel() }
            switch phase {
            case .tracking, .interacting:
                if !galleryDragging {
                    galleryDragging = true
                    galleryPullStart = lastBottomOverscroll
                    galleryPeakBottomPull = 0
                }
            case .idle:
                // Releasing the finger-ended pull: its own onEnded decides.
                if galleryCameraDragActive {
                    galleryDragging = false
                    galleryPeakBottomPull = 0
                    return
                }
                guard galleryDragging else { return }
                galleryDragging = false
                galleryBottomPull = 0
                galleryPeakBottomPull = 0
                // The camera opens only from the finger-tracked pull, which
                // owns the commit. The rubber band just settles the hint, so
                // a release can never open it twice or after a cancel.
                galleryBottomPull = 0
            default:
                break
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
            observedGalleryScroll(size: geometry.size)
            .scrollIndicators(.hidden)
            .nowayHomeMotion(enabled: homeMediaActive)
            // Held still while a cover returns to its card: the closing
            // animation runs over the gallery, and scrolling under it made
            // the content chase the moving card and jump.
            .scrollDisabled(coverDismissing)
            .scrollBounceBehavior(.basedOnSize)
            // The bottom pull tracks the finger itself, so the reveal begins
            // the moment the drag starts at the gallery's end and never waits
            // on a timer or the scroll's rubber-band settling.
            .simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        guard galleryCanPullToCamera,
                              value.translation.height < 0,
                              abs(value.translation.height) > abs(value.translation.width) else {
                            if !galleryCameraDragActive { endGalleryCameraDrag() }
                            return
                        }
                        if !galleryCameraDragActive {
                            // Only a drag that begins at the end of the gallery
                            // opens the camera; an ordinary scroll never does.
                            guard isGalleryAtBottom else { return }
                            galleryCameraDragActive = true
                            galleryCameraPull = CameraPullDecision(screenHeight: galleryScreenHeight)
                            galleryCommitAnnounced = false
                            beginCameraPrewarm()
                        }
                        let pull = -value.translation.height
                        galleryBottomPull = pull
                        let crossed = galleryCameraPull.update(pull: pull)
                        if crossed {
                            galleryCommitAnnounced = true
                        }
                    }
                    .onEnded { _ in
                        let commit = galleryCommitAnnounced
                        endGalleryCameraDrag()
                        guard commit else { return }
                        galleryBottomArmed = false
                        openCameraFromGalleryBottom()
                    }
            )
            .scrollEdgeEffectHidden(true, for: .top)
            .safeAreaBar(edge: .top, spacing: 0) {
                header.anchorPreference(key: GallerySyncLayoutKey.self, value: .bounds) { [.header: $0] }
            }
            // Add the pill after the safe-area bar has drawn. UIKit still
            // creates the gap by rubber-banding; the header never resizes.
            .overlayPreferenceValue(GallerySyncLayoutKey.self) { anchors in
                gallerySyncOverlay(anchors)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                galleryScreenHeight = height
            }
            }
        }
        .overlay {
            if screen == .map && !searching {
                NowayGlobeView(memories: memories) { memory in
                    guard opened == nil else { return }
                    mapOpenedMemoryID = memory.id
                    opened = memory
                }
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if !searching { galleryBottomCameraHint }
        }
        .overlay(alignment: .bottom) {
            if !searching {
                dock
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(searchAnimation, value: searching)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .tint(.gray)
        .guidedStep(onboarding.isActive && screen == .gallery && !searching ? onboarding.step : nil,
                    target: onboarding.usesPanorama ? .camera : .draft,
                    hint: onboarding.usesPanorama ? "Open the camera" :
                        "Open your saved take")
        .guidedStep(finishingGuideTarget == nil ? nil : .completed,
                    target: finishingGuideTarget,
                    hint: finishingGuideTarget == .result ? "View your video" : "Processing video")
        .task(id: finishingGuideTarget) {
            guard let target = finishingGuideTarget else { return }
            do { try await Task.sleep(for: .seconds(target == .processing ? 5 : 8)) }
            catch { return }
            if target == .processing { onboarding.dismissProcessingHint() }
            else { onboarding.dismissResultHint() }
        }
        .task(id: onboarding.usesPanorama) {
            if onboarding.usesPanorama { await onboardingScene.prepare() }
            else { onboardingScene.cancel() }
        }
        .fullScreenCover(item: $opened, onDismiss: { mapOpenedMemoryID = nil }) { memory in
            let fromMap = mapOpenedMemoryID == memory.id
            let memories = viewerMemories(opened: memory)
            // A city opens its chosen video on the initial frame. The usual
            // gallery order would require a later scroll from the first item.
            let pages = fromMap ? [memory] + memories.filter { $0.id != memory.id } : memories
            NowayViewer(memories: pages, startAt: memory.id, selection: memory.id,
                        favorites: favorites, toggleFavorite: toggleFavorite,
                        removeMemory: archiveMemory,
                        archiveTarget: removalTarget(for:),
                        onDismissed: { coverDismissing = false })
        }
        .fullScreenCover(isPresented: $camera, onDismiss: {
            // Present the place screen only after the recorder is gone, so the
            // cover never competes with the recorder for the same update.
            if let pending = pendingSavedClip, store.containsPrivateRecording(pending.url) {
                pendingSavedClip = nil
                savedClip = pending
            }
        }) {
            ClipRecorderView(warmedModel: cameraPrewarm, onboarding: onboarding,
                             destination: store.privateRecordingDirectory) { url in
                guard store.containsPrivateRecording(url) else { return }
                if onboarding.usesPanorama { onboarding.captured(url) }
                // The clip is saved either way; the next screen picks its place
                // and only uploads when preparation is enabled.
                latestLocalCapture = url
                setDraftName(url.lastPathComponent)
                pendingSavedClip = SavedClip(url: url)
                camera = false
            }
            .onAppear {
                cameraPrewarm = nil
                // Only granted access is used: no prompt while the camera
                // is up, and the fix is ready by the time a take is saved.
                placementLocation.prewarm()
            }
            .preferredColorScheme(.dark)
        }
        .sheet(item: $savedClip) { saved in
            ClipPlacementView(clipURL: saved.url, store: store,
                              userLocation: placementLocation,
                              onboarding: onboarding.isTutorialClip(saved.url) ? onboarding : nil,
                              onSubmitted: { jobID in onboarding.submitted(clip: saved.url, jobID: jobID) }) {
                if unsubmittedCaptureName == saved.url.lastPathComponent { setDraftName("") }
            }
                .onDisappear { placementLocation.stop() }
                .presentationBackground(.clear)
        }
        .modifier(RemovalConfirmation(target: $contextRemoval) { target in
            guard let memory = memories.first(where: { $0.stableKey == target.key }) else { return false }
            return await archiveMemory(memory)
        })
        .sheet(isPresented: $showProcessing) {
            NowayProcessingSheet(store: store)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .presentationBackground(.thinMaterial)
        }
        .sheet(item: $shareAfterProcessing, onDismiss: {
            guard let memory = openAfterProcessing else { return }
            openAfterProcessing = nil
            mapOpenedMemoryID = nil
            opened = memory
        }) { memory in
            NowayShareProcessedSheet(memory: memory) { openAfterProcessing = memory }
                .presentationDetents([.height(320)])
                .presentationBackground(.thinMaterial)
                .preferredColorScheme(.dark)
        }
        .overlay {
            if screen == .settings {
                AccountView(
                    onClose: {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.9)) {
                            screen = .gallery
                        }
                    },
                    onSignOut: {
                        screen = .gallery
                        onSignOut()
                    }
                )
                .transition(.move(edge: .trailing))
                .zIndex(1)
            }
        }
        .task {
            store.loadSavedScenes()
            // Check recorder filenames only, off the main actor. Never treat a
            // bundle demo, community clip, or unreadable directory as a fresh user.
            guard let directory = try? store.privateRecordingDirectory(), let draftKey = store.privateDraftKey else { return }
            unsubmittedCaptureName = UserDefaults.standard.string(forKey: draftKey) ?? ""
            let inventory = await Task.detached(priority: .userInitiated) { () -> (URL?, Bool) in
                do {
                    return (try FirstVideoHome.latestSavedCapture(in: directory), true)
                } catch let error as NSError {
                    // A pristine account has no recordings directory yet.
                    return (nil, error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
                }
            }.value
            guard !Task.isCancelled, (try? store.privateRecordingDirectory()) == directory else { return }
            if latestLocalCapture == nil { latestLocalCapture = inventory.0 }
            canReadLocalRecordings = inventory.1
            guard !Task.isCancelled else { return }
            hasLoadedLibrary = true
            migrateLegacyKeys()
            syncNudgeMemory()
            if let key = navigationRequest.memoryRequest { consumeMemoryRequest(key) }
            #if DEBUG
            applyLaunchRouteIfNeeded()
            #endif
            await store.syncVisibly()
        }
        // A job can finish while the app is in the background (a worker
        // publishes the result after the person leaves). Re-sync on return so
        // the gallery shows the ready clip without a relaunch or a pull.
        .onChange(of: homeScenePhase) { _, phase in
            if phase == .active { syncWithServer() }
        }
        .task(id: loadMockVideos) {
            if loadMockVideos {
                let bundled = await NowayMemory.bundledLibrary.value
                guard !Task.isCancelled, loadMockVideos else { return }
                sampleMemories = bundled
            } else {
                sampleMemories = []
            }
        }
        .task(id: videoURLs) { [urls = videoURLs] in
            let locations = await NowayVideoLocationCache.shared.locations(for: urls)
            guard !Task.isCancelled else { return }
            recordedLocations = locations
            syncNudgeMemory()
        }
        .onChange(of: featured) { _, _ in syncNudgeMemory() }
        .onChange(of: memories.map(\.stableKey)) { _, _ in syncNudgeMemory() }
        .onChange(of: store.scenes.count) { _, _ in migrateLegacyKeys() }
        .onChange(of: store.lastCompletedSceneID) { _, _ in
            offerShareForCompletion()
        }
        .onChange(of: navigationRequest.cameraRequested, initial: true) { _, requested in
            if requested { consumeCameraRequest() }
        }
        .onChange(of: navigationRequest.memoryRequest, initial: true) { _, key in
            if let key { consumeMemoryRequest(key) }
        }
        // A queued request is retried whenever a covering screen closes.
        .onChange(of: presentationState) { _, _ in
            if navigationRequest.cameraRequested { consumeCameraRequest() }
            if let key = navigationRequest.memoryRequest { consumeMemoryRequest(key) }
        }
        // A cover that starts closing locks the gallery until it reports it
        // has finished, and a cover that opens drops any pull left over from
        // the gesture that opened it, so the returning screen starts clean.
        .onChange(of: opened?.id) { _, id in
            if id != nil {
                coverDismissing = false
                galleryDragging = false
                galleryBottomPull = 0
                gallerySyncTouchActive = false
                galleryPeakBottomPull = 0
            } else {
                coverDismissing = true
            }
        }
    }

    /// Keeps the nudge pointed at a real memory: the featured card, or the
    /// first one when the carousel has not resolved a selection yet.
    private func syncNudgeMemory() {
        // An outgoing gallery task may finish after an account switch.
        guard let epoch = nudgeEpoch,
              NowayAppleAccount.shared.privateResultBinding?.epoch == epoch else { return }
        guard let memory = featuredMemory ?? carouselMemories.first,
              memory.captureDate != nil, !memory.isPrivatePassthrough else {
            nudge.register(nil)
            return
        }
        nudge.register(epoch)
    }

    /// Opens the memory a notification pointed at, at most once. Held while
    /// another screen covers the gallery, then retried when it closes.
    private func consumeMemoryRequest(_ key: String) {
        guard hasLoadedLibrary, opened == nil, screen != .settings, !camera,
              !showProcessing, savedClip == nil, pendingSavedClip == nil else { return }
        navigationRequest.memoryRequest = nil
        guard let memory = memories.first(where: { $0.stableKey == key })
                ?? Self.sampleMemory(matching: key, in: memories) else { return }
        closeSearch()
        screen = .gallery
        opened = memory
    }

    /// The widget links a cover by its sample number ("1" for the Garden
    /// clip), while the gallery keys that clip as "sample:video:1" or
    /// "sample:depth:1". Matching the number opens the clip the widget shows.
    private static func sampleMemory(matching key: String, in memories: [NowayMemory]) -> NowayMemory? {
        guard !key.isEmpty, key.allSatisfy(\.isNumber) else { return nil }
        return memories.first { $0.isSample && $0.number == key }
    }

    /// Opens the recorder for a widget request, at most once. The URL itself is
    /// validated by `NowayNavigationRequest`; this only presents, and never
    /// stacks a second sheet or cover. If another screen is up the request stays
    /// queued and is retried when it closes.
    private func consumeCameraRequest() {
        // A repeat tap while the camera is already open is satisfied, not
        // queued again, or dismissing it would immediately reopen it.
        if camera {
            navigationRequest.cameraRequested = false
            return
        }
        guard opened == nil, screen != .settings,
              !showProcessing, savedClip == nil, pendingSavedClip == nil else { return }
        navigationRequest.cameraRequested = false
        closeSearch()
        camera = true
    }

    /// Everything that can cover the gallery, collapsed to one value so a
    /// single `onChange` can retry a queued camera request.
    private var presentationState: String {
        [
            camera ? "camera" : "",
            opened == nil ? "" : "viewer",
            screen == .settings ? "settings" : "",
            showProcessing ? "processing" : "",
            savedClip == nil ? "" : "saved",
            pendingSavedClip == nil ? "" : "pendingSaved",
        ]
        .filter { !$0.isEmpty }
        .joined(separator: ",")
    }

    #if DEBUG
    /// QA-only routing to real UI, read once. It needs `--noway-preview`, never
    /// writes preferences or data, and never starts networking or recording.
    /// Example: `--noway-preview --noway-screen=settings`.
    private func applyLaunchRouteIfNeeded() {
        guard !didApplyLaunchRoute else { return }
        didApplyLaunchRoute = true
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--noway-preview") else { return }
        if let screenArgument = arguments.first(where: { $0.hasPrefix("--noway-screen=") }) {
            switch screenArgument.dropFirst("--noway-screen=".count) {
            case "settings": screen = .settings
            case "map": screen = .map
            case "feed", "saved": screen = .gallery
            case "processing": showProcessing = true
            default: break
            }
            // Routes are exclusive: a recognized screen wins over the viewer.
            if screen != .gallery || showProcessing { return }
        }
        if arguments.contains("--noway-open-first-scene"),
           let first = memories.first {
            opened = first
        }
    }
    #endif

    private var dock: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 4) {
                dockButton(NowayLocalized("Stack"), icon: "heart", selected: screen == .gallery,
                           identifier: "noway.nav.gallery", shortcut: "g") {
                    closeSearch()
                    screen = .gallery
                }
                Button {
                    camera = true
                } label: {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 23, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 50, height: 50)
                        .background(.black, in: .circle)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .overlay {
                    Circle()
                        .strokeBorder(.white.opacity(0.55), lineWidth: 1.5)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        .shadow(color: .white.opacity(0.25), radius: 1)
                    .allowsHitTesting(false)
                }
                .guideTarget(.camera)
                .accessibilityIdentifier("noway.nav.camera")
                .accessibilityLabel(NowayLocalized("Open camera"))
                .accessibilityHint(NowayLocalized("Record a clip. Command-R also opens the camera."))
                .keyboardShortcut("r", modifiers: .command)
                dockButton(NowayLocalized("Map"), icon: "map", selected: screen == .map,
                           identifier: "noway.nav.map", shortcut: "m") {
                    closeSearch()
                    screen = .map
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: 260)
            .glassEffect(.regular, in: .capsule)
            .background {
                Color.clear.contentShape(.capsule).onTapGesture {}.accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .offset(y: 8)
    }

    private func closeSearch() {
        withAnimation(searchAnimation) {
            searching = false
            searchFocused = false
            query = ""
        }
    }

    /// Search opens and closes with one shared feel: a soft spring for the
    /// field and the dock, plain easing when motion is reduced.
    private var searchAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .snappy(duration: 0.34, extraBounce: 0.06)
    }

    /// Content swaps between the screen and its search results by blurring
    /// through, so the gallery does not just blink away.
    private var searchContentTransition: AnyTransition {
        reduceMotion ? .opacity : AnyTransition(.blurReplace).combined(with: .opacity)
    }

    private var homeMediaActive: Bool {
        screen == .gallery && presentationState.isEmpty && !searching && !coverDismissing
            && homeScenePhase == .active && !reduceMotion && !onboarding.isActive
            // One card at a time: the held preview owns the motion while open.
            && heldPreviewID == nil
    }

    private func memoryCard(_ memory: NowayMemory, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            memoryButton(memory, cornerRadius: 24,
                         removal: removalTarget(for: memory)) {
                let rim: CGFloat = 3
                NowayCover(memory: memory)
                .nowayTiltParallax(enabled: homeMediaActive)
                .frame(height: max(0, height - 2 * rim))
                .overlay(alignment: .bottomLeading) {
                        HStack(spacing: 3) {
                            Image(systemName: "mappin.and.ellipse")
                            Text(memory.locationLabel)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: .capsule)
                        .padding(7)
                    }
                .nowayGlassFace(cornerRadius: 24, width: rim, highlight: 0.8)
                .frame(height: height)
                .background {
                    Color.clear
                        .glassEffect(.clear, in: .rect(cornerRadius: 24, style: .continuous))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            if let captureDate = memory.captureDate {
                Text(captureDate, format: .dateTime.month(.abbreviated).day())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 5)
                    .accessibilityHidden(true)
            }
        }
    }

    private func dockButton(_ label: String, icon: String, selected: Bool,
                            identifier: String, shortcut: Character,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: selected ? .bold : .medium))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .frame(width: 58, height: 44)
                .background(selected ? Color.gray.opacity(0.18) : .clear, in: .capsule)
                .frame(maxWidth: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(NowayMediaPress())
        .keyboardShortcut(KeyEquivalent(shortcut), modifiers: .command)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
        .accessibilityHint(Text(String(format: NowayLocalized("Command-%@ opens %@ with an external keyboard."), String(shortcut), label)))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }


    private var header: some View {
        let notice = screen == .gallery ? processingNotice : nil
        return VStack(spacing: 0) {
            if searching {
                HStack(spacing: 9) {
                    searchButton
                    TextField(NowayLocalized("Search videos, dates or titles"), text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .glassEffect(.regular, in: .capsule)
                        .transition(.blurReplace)
                }
            } else {
                // The glass controls stay in the header's corners; only the
                // title block between them moves with its words.
                HStack(spacing: 9) {
                    searchButton
                    Spacer(minLength: 0)
                    title(notice)
                    Spacer(minLength: 0)
                    settingsButton
                }
            }
            if screen == .gallery && !searching {
                GalleryHeaderProgressSlot(notice: notice, scroll: effectiveTitleScroll)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .animation(searchAnimation, value: searching)
    }

    /// Search sits in the leading corner of the header.
    private var searchButton: some View {
        Button {
            withAnimation(searchAnimation) {
                if searching { closeSearch() }
                else {
                    searching = true
                    searchFocused = true
                }
            }
        } label: {
            Image(systemName: searching ? "xmark" : "magnifyingglass").frame(width: 24, height: 24)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(NowayLocalized(searching ? "Close search" : "Search"))
        .accessibilityIdentifier("noway.search")
    }

    /// Preferences sit in the trailing corner of the header.
    private var settingsButton: some View {
        Button {
            closeSearch()
            withAnimation(.spring(response: 0.38, dampingFraction: 0.9)) {
                screen = .settings
            }
        } label: {
            Image(systemName: "slider.horizontal.3").frame(width: 24, height: 24)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .keyboardShortcut(",", modifiers: .command)
        .accessibilityLabel(NowayLocalized("Preferences"))
        .accessibilityHint(NowayLocalized("Command-, opens Preferences with an external keyboard."))
        .accessibilityIdentifier("noway.nav.settings")
    }

    private var processingNotice: GalleryProcessingNotice? {
        GalleryProcessingNotice.current(in: store)
    }

    /// The clip a notice is about, so the header can show its frame while the
    /// first job runs instead of leaving the screen empty.
    private var processingSource: URL? {
        guard let notice = processingNotice, notice.kind != .sync else { return nil }
        if let job = store.jobs.first(where: \.isActive)
            ?? store.jobs.first(where: \.needsAttention)
            ?? store.jobs.first(where: \.isReady) {
            return store.sourceURL(for: job.id)
        }
        return latestLocalCapture
    }

    private func title(_ notice: GalleryProcessingNotice?) -> some View {
        let inGallery = screen == .gallery && !searching
        return GalleryHeaderTitle(notice: notice, date: inGallery ? featuredMemory?.captureDate : nil,
                                  reservesDate: inGallery, scroll: effectiveTitleScroll,
                                  reduceMotion: reduceMotion) { waymark }
            .modifier(GalleryHeaderAction(notice: notice,
                                          canOpen: GalleryHeaderScroll.titleOpacity(effectiveTitleScroll) >= 0.5,
                                          openJobs: { onboarding.dismissProcessingHint(); showProcessing = true }))
            .guideTarget(.processing, shape: .rounded(10))
            .accessibilityHidden(GalleryHeaderScroll.titleOpacity(effectiveTitleScroll) == 0)
    }

    /// The Noway way sign, using the same light and dark artwork as the loader.
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder
    private var waymark: some View {
        if let image = UIImage(named: scheme == .dark ? "waymark-light" : "waymark-dark") {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        }
    }

    /// The live scroll offset only matters on Gallery; other tabs and search
    /// always show the title, without resetting the preserved scroll position.
    private var effectiveTitleScroll: CGFloat {
        screen == .gallery && !searching ? headerScroll : 0
    }

    /// Deal every unique memory; only the front and two backs are drawn.
    private var heroMemories: [NowayMemory] {
        var seen = Set<URL>()
        return displayedMemories.filter { seen.insert($0.id).inserted }
    }

    private func heroCarousel(in viewport: CGSize) -> some View {
        let hero = heroMemories
        let size = GalleryHeroLayout.card(in: viewport)
        let focus = GalleryHeroLayout.centerScale(in: viewport, card: size)
        let front = CGSize(width: size.width * focus, height: size.height * focus)
        let height = front.height + 18
        let stride = max(1, min(viewport.width * 0.50, front.width * 0.80))
        let center = hero.firstIndex { $0.id == featured } ?? 0
        return ZStack {
            if hero.isEmpty {
                cameraButton().frame(width: size.width, height: size.height)
            } else {
                HeroPageFrames(driver: heroPage, onSettled: { dealt in
                    if dealt { dealHeroCard(from: center, hero: hero) }
                }) { progress in
                    let frames = GalleryPlayingCardDeck.frames(count: hero.count, front: center,
                                                              progress: reduceMotion ? 0 : progress, width: front.width)
                    ForEach(frames, id: \.index) { card in
                        let memory = hero[card.index]
                        let actualHold = heroHold.playing?.id == hero[center].id
                        let pose = actualHold ? card.pose.whileHolding(front: card.index == center) : card.pose
                        let interactive = card.index == center && !heroPage.pager.active
                        HeroCardPose(base: front, scale: pose.scale, angle: .degrees(pose.angle),
                                     radius: 29 * focus) { size, radius in
                            heroCard(memory, size: size, cornerRadius: radius,
                                     playsVideo: card.index == center && heroPlayingID == memory.id,
                                     tracksMotion: interactive && heroPlayingID == memory.id,
                                     holding: actualHold && card.index == center)
                        }
                        .id(memory.id)
                        .opacity(pose.opacity)
                        .position(x: viewport.width / 2 + pose.dx, y: front.height / 2 + 6 + pose.dy)
                        .zIndex(Double(pose.depth))
                        .allowsHitTesting(interactive)
                        .accessibilityHidden(!interactive)
                    }
                }
            }
        }
        .frame(width: viewport.width, height: height)
        .clipped()
        .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.84),
                   value: heroHold.playing?.id)
        .background {
            HeroDragHostView(pressLock: heroPress, hold: heroHold, canPage: hero.count > 1,
                             holdTarget: { point in
                                 guard gallerySyncEnabled, headerScroll <= 24, !heroPage.pager.active,
                                       hero.indices.contains(center),
                                       HeroHoldDecision.contains(point, viewportWidth: viewport.width,
                                                                 front: front, radius: 29 * focus) else { return nil }
                                 let memory = hero[center]
                                 return NowayHeroHold.Target(id: memory.id, video: memory.video)
                             },
                             canStartHold: { target in
                                 gallerySyncEnabled && headerScroll <= 24 && !heroPage.pager.active
                                     && hero.indices.contains(center) && hero[center].id == target.id
                             },
                             onHold: { heroAudio.silence() },
                             onDrag: { travel in
                                 heroHold.cancel()
                                 heroPage.pager.move(translation: travel, stride: stride, at: CACurrentMediaTime())
                             },
                             onFinish: { travel, velocity, cancelled in
                                 finishHeroDrag(travel, velocity: velocity, cancelled: cancelled,
                                                hero: hero, center: center, stride: stride)
                             })
        }
        .accessibilityScrollAction { edge in
            guard hero.count > 1 else { return }
            guard !heroPage.pager.active else { return }
            let side: CGFloat
            switch edge {
            case .leading: side = 1
            case .trailing: side = -1
            default: return
            }
            if heroPage.pager.deal(toward: side, at: CACurrentMediaTime(), reduceMotion: reduceMotion) == true {
                dealHeroCard(from: center, hero: hero)
            }
        }
        .onChange(of: gallerySyncEnabled) { _, visible in
            if !visible { heroHold.cancel(); heroAudio.silence() }
        }
        .onDisappear {
            heroHold.cancel()
            heroPage.pager = GalleryPhysicalDeckPager()
            heroAudio.reset(to: nil)
        }
        .task(id: hero.map(\.id)) {
            heroHold.cancel()
            heroPage.pager = GalleryPhysicalDeckPager()
            guard let first = hero.first else {
                featured = nil
                heroPlayingID = nil
                heroAudio.reset(to: nil)
                return
            }
            if !hero.contains(where: { $0.id == featured }) { featured = first.id }
            if heroAudio.settledID != featured { heroAudio.reset(to: featured) }
            heroPlayingID = featured
        }
    }

    private func finishHeroDrag(_ travel: CGFloat, velocity: CGFloat, cancelled: Bool,
                                hero: [NowayMemory], center: Int, stride: CGFloat) {
        guard heroPage.pager.isDragging else { return }
        if !cancelled {
            heroPage.pager.move(translation: travel, stride: stride, at: CACurrentMediaTime())
        }
        let result = heroPage.pager.release(velocity: velocity, stride: stride, at: CACurrentMediaTime(),
                                            cancelled: cancelled, reduceMotion: reduceMotion)
        if result == true { dealHeroCard(from: center, hero: hero) }
    }

    private func dealHeroCard(from center: Int, hero: [NowayMemory]) {
        guard hero.count > 1 else { return }
        let index = GalleryPlayingCardDeck.wrap(center + 1, count: hero.count)
        let id = hero[index].id
        guard id != featured else { return }
        featured = id
        settleHeroPlayback(on: id)
    }

    private func settleHeroPlayback(on id: URL) {
        heroAudio.settle(on: id, mayPlay: gallerySyncEnabled && headerScroll <= 24
                         && heldPreviewID == nil && heroHold.playing == nil)
        heroPlayingID = id
    }

    private func heroCard(_ memory: NowayMemory, size: CGSize, cornerRadius: CGFloat,
                          playsVideo: Bool, tracksMotion: Bool, holding: Bool) -> some View {
        let rim: CGFloat = 2
        return memoryButton(memory, cornerRadius: cornerRadius, heartSize: 20, isHeroCard: true,
                            removal: removalTarget(for: memory)) {
            ZStack(alignment: .bottomLeading) {
                heroMedia(memory, playsVideo: playsVideo, tracksMotion: tracksMotion, holding: holding)
                HStack(spacing: 3) {
                    Image(systemName: "mappin.and.ellipse")
                    Text(memory.locationLabel)
                }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: .capsule)
                    .padding(9)
            }
            .frame(width: max(0, size.width - 2 * rim), height: max(0, size.height - 2 * rim))
            .nowayGlassFace(cornerRadius: cornerRadius, width: rim)
            .frame(width: size.width, height: size.height)
        }
    }

    /// The featured card's still and its playing clip, both riding the same
    /// tilt parallax so the media moves together whether it plays or not.
    private func heroMedia(_ memory: NowayMemory, playsVideo: Bool, tracksMotion: Bool, holding: Bool) -> some View {
        ZStack {
            NowayCover(memory: memory, prefersVideoFrame: true)
            if holding {
                NowayHeroHeldSurface(playback: heroHold.media)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else if playsVideo && heldPreviewID == nil && opened == nil && !camera && screen == .gallery {
                NowayLoop(url: memory.video, claimFirstPass: { stop in
                    heroAudio.take(for: memory.id, stop: stop)
                })
            }
        }
        .nowayDeckParallax(tracksMotion: tracksMotion && homeMediaActive)
    }

    /// The bottom pull opens the camera only on the plain gallery, and only
    /// once there are more than six cards to scroll through.
    private var galleryCanPullToCamera: Bool {
        screen == .gallery && !searching && firstVideoHome != .invitation && firstVideoHome != .restoring && memories.count > 6
    }

    /// How far past the bottom the person must pull before releasing opens
    /// the camera. Keeping it near the hint's full reveal makes the pull tense
    /// rather than instant.
    private var galleryPullTrigger: CGFloat {
        galleryCanPullToCamera ? 80 : 0
    }
    /// Pull distance that fully reveals the bottom camera hint.
    private var galleryHintReveal: CGFloat { galleryPullTrigger + 14 }

    /// True when the gallery is scrolled to its end (or its content is shorter
    /// than the screen), which is where an upward pull means "open camera".
    private var isGalleryAtBottom: Bool {
        lastBottomOverscroll > 0 || headerScroll >= galleryMaxScroll - 2
    }

    /// The scroll's end, derived from what the scroll geometry reported.
    private var galleryMaxScroll: CGFloat {
        max(galleryContentHeight - galleryViewportHeight, 0)
    }

    /// Sets the camera session up in the background while the pull reveals it.
    /// It asks for no permission and starts no recording; the recorder still
    /// does both when it appears.
    private func beginCameraPrewarm() {
        guard !onboarding.usesPanorama else { return }
        if cameraPrewarm == nil { cameraPrewarm = ClipRecorderModel() }
        let model = cameraPrewarm
        Task { await model?.prewarm() }
    }

    /// Ends a finger-tracked pull: the reveal springs back unless the camera
    /// is opening.
    private func endGalleryCameraDrag() {
        galleryCameraDragActive = false
        galleryCameraPull.reset()
        galleryCommitAnnounced = false
        if !camera {
            withAnimation(.easeOut(duration: 0.2)) { galleryBottomPull = 0 }
        }
    }

    private var gallerySyncEnabled: Bool {
        screen == .gallery && !searching && presentationState.isEmpty
            && !coverDismissing && homeScenePhase == .active
    }

    private func gallerySyncOverlay(_ anchors: GallerySyncLayoutKey.Value) -> some View {
        GeometryReader { proxy in
            if gallerySyncEnabled, gallerySyncTouchActive, let header = anchors[.header], let cards = anchors[.cards],
               let top = GalleryTopPullDecision.pillTop(headerBottom: proxy[header].maxY,
                                                        cardTop: proxy[cards].minY) {
                let gap = proxy[cards].minY - proxy[header].maxY
                let reveal = GalleryTopPullDecision.revealProgress(overscroll: gap)
                gallerySyncHint(reveal: reveal)
                    .position(x: proxy.size.width / 2, y: top + GalleryTopPullDecision.pillHeight / 2)
            }
        }
        .allowsHitTesting(false)
    }

    /// Fetches the scene catalog, jobs and feed from the server. The pull that
    /// started it shows its live status in the header.
    private func syncWithServer() {
        guard gallerySyncEnabled, !store.isSyncing,
              Date().timeIntervalSince(lastGallerySync) > 2 else { return }
        lastGallerySync = Date()
        Task(priority: .userInitiated) { await store.syncVisibly() }
    }

    /// A spinner that drops out from behind the header while the gallery is
    /// pulled past its top. Actual sync status appears in the header.
    private func gallerySyncHint(reveal: CGFloat) -> some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.mini)
                .tint(.gray)
                .rotationEffect(.degrees(Double(1 - reveal) * -120))
            NowayText("Pull to sync")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: GalleryTopPullDecision.pillHeight)
        .glassEffect(.regular, in: .capsule)
        .opacity(Double(reveal))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(NowayLocalized("Pull to sync"))
        .accessibilityHidden(reveal < 0.6)
        .accessibilityIdentifier("noway.sync")
    }

    /// An unframed plus above the dock, revealed by pulling past the gallery's bottom.
    private var galleryBottomCameraHint: some View {
        let reveal = min(galleryBottomPull / max(galleryHintReveal, 1), 1)
        return Button(action: openCameraFromGalleryBottom) {
            Image(systemName: "plus")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.primary)
                .scaleEffect(0.6 + 0.4 * reveal)
                .frame(width: 60, height: 60)
                .contentShape(.rect)
        }
        .buttonStyle(NowayMediaPress())
        .padding(.bottom, 84)
        .opacity(Double(reveal))
        .allowsHitTesting(reveal > 0.6)
        .accessibilityLabel(NowayLocalized("Open camera"))
        .accessibilityHidden(reveal < 0.6)
    }

    private func openCameraFromGalleryBottom() {
        guard !camera, opened == nil, screen == .gallery, memories.count > 6 else { return }
        closeSearch()
        camera = true
    }

    private func cameraButton() -> some View {
        Button {
            camera = true
        } label: {
            Image(systemName: "camera.fill")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(NowayLocalized("Open camera"))
    }

    private func memoryButton<Content: View>(_ memory: NowayMemory, cornerRadius: CGFloat,
                                             heartSize: CGFloat = 16, isHeroCard: Bool = false,
                                             removal: RemovalTarget? = nil,
                                             @ViewBuilder content: () -> Content) -> some View {
        let opener = Button {
            guard !isHeroCard || heroPress.trace.allowsActivation else { return }
            activateMemory(memory)
        } label: {
            // Clip only the inset media, never the independent glass layer.
            // The continuous outer shape remains the card’s tap target.
            content()
                .contentShape(.rect(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(NowayMediaPress())
        return memoryContextMenu(for: memory, content: opener, enabled: true, removal: removal)
        .guideTarget(memory.stableKey == onboardingResultKey ? .result : nil, shape: .rounded(cornerRadius))
        .accessibilityIdentifier("noway.memory.open")
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        // VoiceOver activation is an explicit action, not the end of the last
        // physical drag, so it remains usable after a scroll or canceled touch.
        .accessibilityAction { activateMemory(memory) }
        .accessibilityLabel([memory.title, memory.captureDate?.formatted(date: .long, time: .omitted)]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(NowayLocalized("Hold to play, tap to open"))
        // A sibling of the card, not part of its button: tapping the heart
        // toggles the favorite without opening the memory.
        .overlay(alignment: .topTrailing) {
            favoriteButton(memory, heartSize: heartSize)
        }
    }

    /// Every card gets the native menu. The hero also owns a press-and-release
    /// hold for playback; a long press that becomes the menu releases it.
    @ViewBuilder
    private func memoryContextMenu<Content: View>(
        for memory: NowayMemory, content: Content, enabled: Bool,
        removal: RemovalTarget? = nil
    ) -> some View {
        if enabled {
            content.contextMenu {
                let favorited = favorites.contains(memory.stableKey)
                Button {
                    toggleFavorite(memory)
                } label: {
                    Label(NowayLocalized(favorited ? "Remove from favorites" : "Add to favorites"),
                          systemImage: favorited ? "heart.fill" : "heart")
                }
                ShareLink(item: memory.video) {
                    Label(NowayLocalized("Share"), systemImage: "square.and.arrow.up")
                }
                if let removal {
                    Button {
                        contextRemoval = removal
                    } label: {
                        Label(NowayLocalized("Archive video"), systemImage: "archivebox")
                    }
                }
            } preview: {
                NowayHeldPreview(memory: memory)
                    .onAppear {
                        heldPreviewID = memory.id
                        heroAudio.silence()
                    }
                    .onDisappear { if heldPreviewID == memory.id { heldPreviewID = nil } }
            }
        } else {
            content
        }
    }

    private func activateMemory(_ memory: NowayMemory) {
        guard opened == nil else { return }
        if memory.stableKey == onboardingResultKey { onboarding.dismissResultHint() }
        opened = memory
    }

    /// The archive action offered by a library card.
    private func removalTarget(for memory: NowayMemory) -> RemovalTarget? {
        let sceneID = memory.isMock ? String(memory.stableKey.dropFirst(5)) : memory.stableKey
        guard memory.isSample || store.serverJobID(for: sceneID) != nil else { return nil }
        return RemovalTarget(key: memory.stableKey, title: memory.title)
    }

    private func archiveMemory(_ memory: NowayMemory) async -> Bool {
        if memory.isSample {
            NowaySampleArchive.shared.archive(memory.stableKey)
            return true
        }
        let sceneID = memory.isMock ? String(memory.stableKey.dropFirst(5)) : memory.stableKey
        return await store.remove(sceneID: sceneID)
    }

    /// The thin heart on every card: outlined when the memory is not a
    /// favorite, filled when it is.
    private func favoriteButton(_ memory: NowayMemory, heartSize: CGFloat) -> some View {
        let favorited = favorites.contains(memory.stableKey)
        // The small grid hearts sit a touch further into the corner than the
        // large carousel ones.
        let nudge: CGSize = heartSize <= 16 ? CGSize(width: 3, height: -3) : .zero
        return Button {
            withAnimation(searchAnimation) { toggleFavorite(memory) }
        } label: {
            Image(systemName: favorited ? "heart.fill" : "heart")
                .font(.system(size: heartSize, weight: favorited ? .semibold : .light))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(NowayMediaPress())
        .accessibilityIdentifier("noway.memory.favorite")
        .accessibilityLabel(NowayLocalized(favorited ? "Remove from favorites" : "Add to favorites"))
        .accessibilityAddTraits(favorited ? .isSelected : [])
        .padding(heartSize * 0.25)
        .offset(nudge)
    }
}

private struct NowayMediaPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.76 : 1)
    }
}

/// A clip waiting for the archive confirmation.
struct RemovalTarget: Identifiable {
    /// The stable memory key to archive.
    let key: String
    let title: String
    var id: String { key }
}

/// Asks before archiving a clip, then runs it. Shared by the gallery's
/// card menu and the viewer so both say the same thing.
struct RemovalConfirmation: ViewModifier {
    @Binding var target: RemovalTarget?
    let remove: (RemovalTarget) async -> Bool
    @State private var busy = false

    func body(content: Content) -> some View {
        content.alert(
            NowayLocalized("Archive video?"),
            isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
            presenting: target
        ) { removal in
            Button(NowayLocalized("Archive")) {
                guard !busy else { return }
                busy = true
                Task { @MainActor in
                    defer { busy = false }
                    _ = await remove(removal)
                }
            }
            Button(NowayLocalized("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(NowayLocalized("You can restore it in Preferences."))
        }
    }
}

/// An opaque inset keeps the underlying native glass off the picture.
/// A hairline catches light at both ends, including the lower edge if
/// native refraction alone is hard to see against the video or backdrop.
private struct NowayGlassFace: ViewModifier {
    let cornerRadius: CGFloat
    let width: CGFloat
    let highlight: Double

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(.black)
            .clipShape(.rect(cornerRadius: max(0, cornerRadius - width), style: .continuous))
            .padding(width)
            .overlay {
                outline.strokeBorder(
                    LinearGradient(stops: [
                        .init(color: .white.opacity(0.66 * highlight), location: 0),
                        .init(color: .white.opacity(0.15 * highlight), location: 0.42),
                        .init(color: .white.opacity(0.24 * highlight), location: 0.76),
                        .init(color: .white.opacity(0.58 * highlight), location: 1)
                    ], startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

private extension View {
    func nowayGlassFace(cornerRadius: CGFloat, width: CGFloat, highlight: Double = 1) -> some View {
        modifier(NowayGlassFace(cornerRadius: cornerRadius, width: width, highlight: highlight))
    }
}

/// A gesture has one cancellable dwell. It can't re-arm after a scroll,
/// a fast out-and-back movement, or the end of its original touch.
private struct HeroHoldDecision {
    static let dwell: Duration = .milliseconds(400)
    private var generation: UInt64 = 0
    private(set) var pending: UInt64?

    mutating func begin() -> UInt64 {
        generation &+= 1
        pending = generation
        return generation
    }

    mutating func invalidate() { pending = nil }

    mutating func consume(_ ticket: UInt64) -> Bool {
        guard pending == ticket else { return false }
        invalidate()
        return true
    }

    static func contains(_ point: CGPoint, viewportWidth: CGFloat, front: CGSize, radius: CGFloat) -> Bool {
        let bounds = CGRect(x: (viewportWidth - front.width) / 2, y: 6, width: front.width, height: front.height)
        guard front.width > 0, front.height > 0, bounds.contains(point) else { return false }
        // The existing 44 pt favorite button with 5 pt inset/padding sits
        // above the card. A press there must never trigger the card preview.
        if point.x >= bounds.maxX - 54 && point.y <= bounds.minY + 54 { return false }
        let r = max(0, min(radius, bounds.width / 2, bounds.height / 2))
        let dx = point.x - min(max(point.x, bounds.minX + r), bounds.maxX - r)
        let dy = point.y - min(max(point.y, bounds.minY + r), bounds.maxY - r)
        return dx * dx + dy * dy <= r * r
    }
}

private extension GalleryPlayingCardDeck.Pose {
    func whileHolding(front: Bool) -> Self {
        var next = self
        next.dy -= front ? 5 : 11
        if !front {
            next.scale *= 0.96
            next.angle += dx < 0 ? -4 : 4
        }
        return next
    }
}

@MainActor @Observable
private final class NowayHeroHold {
    struct Target {
        let id: URL
        let video: URL
    }

    let media = GalleryHeldPlayback()
    private(set) var playing: Target?
    @ObservationIgnored private var decision = HeroHoldDecision()
    @ObservationIgnored private var dwell: Task<Void, Never>?

    func arm(_ target: Target, canStart: @escaping () -> Bool, onStart: @escaping () -> Void) {
        cancel()
        let ticket = decision.begin()
        dwell = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: HeroHoldDecision.dwell)
            } catch { return }
            guard let self, !Task.isCancelled, self.decision.consume(ticket), canStart() else { return }
            onStart()
            self.media.present(target.video)
            self.playing = target
        }
    }

    func cancel() {
        decision.invalidate()
        dwell?.cancel()
        dwell = nil
        // Called in the actual touch end/cancel event, not in SwiftUI's
        // delayed view dismissal: mute and stop before the deck settles.
        if playing != nil { media.dismiss() }
        playing = nil
    }
}

/// Renders the hero's already-owned player. SwiftUI presentation never starts
/// or re-starts audible playback, even if view updates arrive after release.
private struct NowayHeroHeldSurface: UIViewRepresentable {
    let playback: GalleryHeldPlayback

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isOpaque = false
        view.videoLayer.player = playback.player
        view.videoLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {}
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.videoLayer.player = nil }
}

/// The lifted preview of a held card: the clip plays at its own aspect
/// ratio, the way the system previews a photo, only with motion.
private struct NowayHeldPreview: View {
    let memory: NowayMemory
    @State private var measuredAspect: CGFloat?
    @State private var presented = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var aspect: CGFloat {
        memory.knownAspectRatio ?? measuredAspect ?? 9 / 16
    }

    var body: some View {
        NowayLiftGlassPlate(aspect: aspect) {
            ZStack {
                NowayCover(memory: memory)
                // Holding a card plays it with sound, even when the carousel
                // itself is still silent.
                NowayHeldVideo(url: memory.video, presented: presented)
            }
            // Tilt inside the fixed plate, so the rim and corners stay put.
            .nowayPreviewParallax(enabled: presented && !reduceMotion)
        }
        .onAppear { presented = true }
        .onDisappear { presented = false }
        .task(id: memory.id) {
            guard memory.knownAspectRatio == nil, measuredAspect == nil,
                  let track = try? await AVURLAsset(url: memory.video)
                    .loadTracks(withMediaType: .video).first,
                  let naturalSize = try? await track.load(.naturalSize),
                  let transform = try? await track.load(.preferredTransform)
            else { return }
            let presented = naturalSize.applying(transform)
            let width = abs(presented.width), height = abs(presented.height)
            guard width > 1, height > 1, !Task.isCancelled else { return }
            measuredAspect = width / height
        }
    }
}

/// The native menu is hosted outside the gallery's SwiftUI scene tree. Gate
/// its player on the real presentation window, not its inherited scenePhase.
private struct NowayHeldVideo: UIViewRepresentable {
    let url: URL
    let presented: Bool

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        let media = GalleryHeldPlayback()
        var url: URL?
        var presented = false

        func apply() {
            if presented, let url, window?.windowScene?.activationState == .foregroundActive {
                media.present(url)
            } else {
                media.dismiss()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
            center.removeObserver(self, name: UIScene.willDeactivateNotification, object: nil)
            if let scene = window?.windowScene {
                center.addObserver(self, selector: #selector(activate), name: UIScene.didActivateNotification, object: scene)
                center.addObserver(self, selector: #selector(deactivate), name: UIScene.willDeactivateNotification, object: scene)
            }
            apply()
        }

        @objc private func activate() { apply() }
        @objc private func deactivate() { media.dismiss() }

        #if DEBUG
        // Only exposed when running the app with its synthetic UI-test route.
        // XCTest samples the clock twice rather than trusting a "play" intent.
        override var accessibilityValue: String? {
            get {
                guard isAccessibilityElement else { return nil }
                let player = media.player
                let seconds = player.currentTime().seconds
                guard seconds.isFinite, videoLayer.isReadyForDisplay, player.timeControlStatus == .playing,
                      !player.isMuted, player.volume > 0 else { return nil }
                return String(Int(seconds * 1000))
            }
            set { super.accessibilityValue = newValue }
        }
        #endif
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isOpaque = false
        view.videoLayer.player = view.media.player
        view.videoLayer.videoGravity = .resizeAspectFill
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--noway-preview") {
            view.isAccessibilityElement = true
            view.accessibilityIdentifier = "noway.heldVideo.clock"
        }
        #endif
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.url = url
        view.presented = presented
        view.apply()
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.presented = false
        view.apply()
        view.videoLayer.player = nil
    }
}

/// The context menu animates this one surface; the glass travels with the
/// lifted clip instead of creating a second presentation or a screen backdrop.
private struct NowayLiftGlassPlate<Content: View>: View {
    let aspect: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        let width: CGFloat = 300
        let rim: CGFloat = 5
        let radius: CGFloat = 32
        let ratio = aspect.isFinite && aspect > 0 ? aspect : 9 / 16
        let height = width / ratio

        content()
            .aspectRatio(ratio, contentMode: .fill)
            .frame(width: width - 2 * rim, height: max(0, height - 2 * rim))
            .nowayGlassFace(cornerRadius: radius, width: rim)
            .background {
                Color.clear
                    .glassEffect(.regular, in: .rect(cornerRadius: radius, style: .continuous))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct GalleryProcessingNotice: Equatable {
    enum Kind: Equatable { case sync, active, transfer, failed }
    // Keep the visible status short; the sheet and VoiceOver retain stage detail.
    var headline: String {
        switch kind {
        case .sync, .transfer: "Syncing"
        case .active: "Running"
        case .failed: "Error"
        }
    }

    @MainActor
    static func current(in store: NowayProcessingStore) -> Self? {
        resolve(isSyncing: store.isSyncing, jobs: store.jobs)
    }

    static func resolve(isSyncing: Bool, jobs: [NowayProcessingJob]) -> Self? {
        // Sending a clip is not a state of its own: its job appears when the
        // server accepts it, so no transient upload step is shown.
        // A manual/launch sync must be visible even when the last server snapshot
        // left a job queued. On completion report the latest job, not a timer.
        if isSyncing { return Self(kind: .sync, label: "Syncing", fraction: nil) }
        let active = jobs.first { $0.isActive && $0.status != "queued" }
            ?? jobs.first(where: \.isActive)
        if let active {
            let transfer = active.status == "downloading" || active.phase == "transferring"
            return Self(kind: transfer ? .transfer : .active, label: active.presentation.label,
                        fraction: active.presentation.fraction)
        }
        if let failed = jobs.first(where: \.needsAttention) {
            return Self(kind: .failed, label: failed.presentation.label, fraction: nil)
        }
        return nil
    }
    let kind: Kind
    let label: String
    let fraction: Double?
    var offersJobSheet: Bool { kind == .active }
    var measuredFraction: Double? {
        guard kind == .active, let fraction,
              fraction.isFinite, (0...1).contains(fraction) else { return nil }
        return fraction
    }
    var visualPercent: Int? {
        guard kind == .active, let measuredFraction else { return nil }
        return Int((measuredFraction * 100).rounded(.down))
    }
    var accessibilityProgress: String {
        guard let measuredFraction else { return "" }
        return String(format: NowayLocalized("%d percent"), Int((measuredFraction * 100).rounded(.down)))
    }
}

/// Opacity only. The header never changes its footprint or follows the gallery.
private enum GalleryHeaderScroll {
    static func titleOpacity(_ offset: CGFloat) -> Double { opacity(offset, distance: 48) }
    static func stripOpacity(_ offset: CGFloat) -> Double { opacity(offset, distance: 24) }

    private static func opacity(_ offset: CGFloat, distance: CGFloat) -> Double {
        1 - Double(min(max(offset, 0) / distance, 1))
    }
}

/// Status replaces the wordmark inside the same fixed-height row and uses its
/// type style. The header's date and side controls have the same geometry.
private struct GalleryHeaderTitle<Mark: View>: View {
    let notice: GalleryProcessingNotice?
    let date: Date?
    var reservesDate = false
    let scroll: CGFloat
    let reduceMotion: Bool
    @ViewBuilder let mark: () -> Mark

    /// The same gap on both sides of the words, whatever they say.
    private static var gap: CGFloat { 8 }

    /// While a notice is showing, the title alternates between the app name and
    /// the status every few seconds, so the wordmark and the work share the row.
    @State private var showingStatus = false
    private static var statusPeriod: Duration { .seconds(5) }

    private var swap: Animation? {
        reduceMotion ? .easeOut(duration: 0.2) : .snappy(duration: 0.36, extraBounce: 0.04)
    }

    /// A failure is not a running state: the title stays "Noway" and the
    /// chevron turns red, so the header never alternates away from the name.
    private var isFailed: Bool { notice?.kind == .failed }

    /// The first half of each period shows the name, the second the status, so
    /// a running job reads as "Noway … Running … Noway … Running".
    private var showingStatusNow: Bool {
        notice != nil && !isFailed && showingStatus
    }

    var body: some View {
        VStack(spacing: 1) {
            // Mark, words and chevron are one block: nothing is pinned to the
            // header's edges, and the gap never depends on the text length.
            HStack(spacing: Self.gap) {
                mark().frame(width: 26, height: 26).accessibilityHidden(true)
                title
                // A failure replaces the disclosure chevron with a red warning,
                // so the header shows the error without naming it.
                Image(systemName: isFailed ? "exclamationmark.circle.fill" : "chevron.down")
                    .font(.system(size: isFailed ? 12 : 10, weight: .semibold))
                    .foregroundStyle(isFailed ? Color.red : Color.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            .font(.system(size: 25, weight: .heavy, design: .monospaced))
            .tracking(-1.3)
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .frame(height: 30)
            if reservesDate || date != nil {
                // Holds the date's line, not its width: a long date must not
                // stretch the block and push the icons away from the words.
                Text(verbatim: " ")
                    .font(.caption)
                    .accessibilityHidden(true)
                    .overlay { dateText }
            }
        }
        .animation(swap, value: showingStatusNow)
        .opacity(GalleryHeaderScroll.titleOpacity(scroll))
        .task(id: notice?.headline) {
            guard notice != nil, !isFailed else {
                showingStatus = false
                return
            }
            // Show the status the moment work starts, so a refresh is never
            // hidden behind the wordmark for the first half period.
            showingStatus = true
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.statusPeriod / 2)
                guard !Task.isCancelled else { return }
                showingStatus.toggle()
            }
        }
    }

    /// One text whose width follows what it says, so the icons stay beside the
    /// words instead of at fixed positions.
    private var title: some View {
        Text(titleText)
            .contentTransition(reduceMotion ? .opacity : .interpolate)
    }

    private var titleText: String {
        guard showingStatusNow, let notice else { return "Noway" }
        return NowayLocalized(notice.headline)
    }

    @ViewBuilder
    private var dateText: some View {
        if let date {
            Text(date, format: .dateTime.month(.wide).day().year())
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: date)
        }
    }
}

private struct GalleryHeaderAction: ViewModifier {
    let notice: GalleryProcessingNotice?
    let canOpen: Bool
    let openJobs: () -> Void

    func body(content: Content) -> some View {
        let opensJobs = canOpen && (notice?.offersJobSheet == true || notice?.kind == .failed)
        content
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHidden(opensJobs)
            .overlay {
                if opensJobs, let notice {
                    Button(action: openJobs) {
                        Color.clear
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(NowayMediaPress())
                    .accessibilityLabel(NowayLocalized(notice.headline))
                    .accessibilityValue([notice.headline == notice.label ? "" : NowayLocalized(notice.label),
                                         notice.accessibilityProgress].filter { !$0.isEmpty }.joined(separator: ", "))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHint(NowayLocalized("Shows processing jobs and retries"))
                    .accessibilityIdentifier("noway.processing")
                }
            }
    }
}

/// A layout row below the title/date, rather than a border overlay on them.
/// The same slot is reserved when idle so the deck doesn't jump on state changes.
private struct GalleryHeaderProgressSlot: View {
    let notice: GalleryProcessingNotice?
    let scroll: CGFloat

    var body: some View {
        let opacity = GalleryHeaderScroll.stripOpacity(scroll)
        let visibleNotice = opacity > 0 ? notice : nil
        VStack(spacing: 1) {
            Color.clear
                .frame(height: 12)
                .overlay(alignment: .trailing) {
                    if let percent = visibleNotice?.visualPercent {
                        Text(Double(percent) / 100, format: .percent.precision(.fractionLength(0)))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            Color.clear
                .frame(height: 5)
                .overlay {
                    // A failure has no progress to report; the header shows it
                    // through the red chevron instead of a bar.
                    if let visibleNotice, visibleNotice.kind != .failed {
                        NowayProgressBar(fraction: visibleNotice.measuredFraction)
                    }
                }
        }
        .padding(.top, 2)
        .opacity(opacity)
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// Decodes only a saved local clip for the small header poster.
private struct NowayNoticePoster: View {
    let source: URL
    @State private var displayed: URL?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.white.opacity(0.09))
            if let image, displayed == source {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "film.stack").font(.caption).foregroundStyle(.secondary)
            }
        }
        .clipped()
        .task(id: source) {
            displayed = nil; image = nil
            guard let frame = await NowayCapturePoster.frame(from: source), !Task.isCancelled else { return }
            image = UIImage(cgImage: frame); displayed = source
        }
    }
}

private struct NowayProgressBar: View {
    let fraction: Double?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var track: Color { scheme == .dark ? .white.opacity(0.16) : Color(white: 0.53) }
    private var fill: Color { scheme == .dark ? .white.opacity(0.85) : Color(white: 0.10) }
    private static let segmentFraction: CGFloat = 0.28
    private static let sweepPeriod: TimeInterval = 1.65

    /// The segment enters from outside the left and leaves past the right;
    /// when the cycle restarts it is entirely clipped on both frames.
    static func sweepOffset(width: CGFloat, elapsed: TimeInterval) -> CGFloat {
        let cycle = elapsed.truncatingRemainder(dividingBy: sweepPeriod) / sweepPeriod
        return width * ((1 + segmentFraction) * CGFloat(cycle) - segmentFraction)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                if let fraction {
                    Capsule().fill(fill)
                        .frame(width: width * CGFloat(fraction))
                        .animation(reduceMotion ? nil : .linear(duration: 0.1), value: fraction)
                } else if !reduceMotion {
                    TimelineView(.animation(minimumInterval: 1 / 30.0)) { context in
                        Capsule().fill(fill)
                            .frame(width: width * Self.segmentFraction)
                            .offset(x: Self.sweepOffset(width: width, elapsed: context.date.timeIntervalSinceReferenceDate))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .clipShape(.capsule)
            .environment(\.layoutDirection, .leftToRight)
        }
        .frame(height: 5)
    }
}

/// Lay out each card at its real animated size before registering the glass.
/// Applying scaleEffect to an existing glass effect leaves the compositor
/// with the original registration bounds.
@MainActor @Observable
private final class HeroPageDriver {
    var pager = GalleryPhysicalDeckPager()
}

/// Only the carousel observes continuous finger motion and snap frames. The
/// month grid, header and gallery catalog do not depend on this clock.
private struct HeroPageFrames<Content: View>: View {
    let driver: HeroPageDriver
    let onSettled: (Bool) -> Void
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        let end = driver.pager.settlingUntil
        TimelineView(.animation(paused: end == nil)) { _ in
            ZStack { content(driver.pager.progress(at: CACurrentMediaTime())) }
        }
        .task(id: end) {
            guard let end else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, end - CACurrentMediaTime())))
                try Task.checkCancellation()
                guard driver.pager.settlingUntil == end else { return }
                if let dealt = driver.pager.finish(at: CACurrentMediaTime()) { onSettled(dealt) }
            } catch { /* superseded by a fresh grab or removed from the gallery */ }
        }
    }
}

private struct HeroCardPose<Content: View>: View {
    let base: CGSize
    let scale: CGFloat
    let angle: Angle
    let radius: CGFloat
    @ViewBuilder let content: (CGSize, CGFloat) -> Content

    var body: some View {
        let size = CGSize(width: base.width * scale, height: base.height * scale)
        let radius = self.radius * scale

        content(size, radius)
            .rotationEffect(angle)
            .background {
                // Supply the rotated path directly to Liquid Glass as well.
                // Its layout bounds enclose the rotated corners; the
                // non-rotated card remains the hit and page layout reference.
                let cosine = abs(cos(angle.radians))
                let sine = abs(sin(angle.radians))

                Color.clear
                    .frame(width: size.width * cosine + size.height * sine,
                           height: size.width * sine + size.height * cosine)
                    .glassEffect(.clear, in: HeroGlassOutline(size: size, radius: radius, angle: angle))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct HeroGlassOutline: Shape {
    let size: CGSize
    let radius: CGFloat
    let angle: Angle

    func path(in rect: CGRect) -> Path {
        let card = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        let pose = CGAffineTransform(rotationAngle: angle.radians)
            .concatenating(CGAffineTransform(translationX: rect.midX, y: rect.midY))
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: card).applying(pose)
    }
}

/// Both hosts attach to the same vertical UIScrollView, but only the
/// horizontal router participates in failure arbitration. It can receive
/// touches only inside the hero region, never over the rest of the gallery.
private struct GalleryTopPullObserver: UIViewRepresentable {
    let enabled: Bool
    let onTracking: (Bool) -> Void
    let onCommit: () -> Void

    func makeUIView(context: Context) -> GalleryGestureHost { GalleryGestureHost(mode: .topSync) }

    func updateUIView(_ view: GalleryGestureHost, context: Context) {
        view.syncEnabled = enabled
        view.onTracking = onTracking
        view.onCommit = onCommit
    }
}

private struct HeroDragHostView: UIViewRepresentable {
    let pressLock: CarouselPressLock
    let hold: NowayHeroHold
    let canPage: Bool
    let holdTarget: (CGPoint) -> NowayHeroHold.Target?
    let canStartHold: (NowayHeroHold.Target) -> Bool
    let onHold: () -> Void
    let onDrag: (CGFloat) -> Void
    let onFinish: (CGFloat, CGFloat, Bool) -> Void

    func makeUIView(context: Context) -> GalleryGestureHost { GalleryGestureHost(mode: .hero) }

    func updateUIView(_ view: GalleryGestureHost, context: Context) {
        view.pressLock = pressLock
        view.hold = hold
        view.canPage = canPage
        view.holdTarget = holdTarget
        view.canStartHold = canStartHold
        view.onHold = onHold
        view.onHeroDrag = onDrag
        view.onHeroFinish = onFinish
    }
}

private final class GalleryGestureHost: UIView, UIGestureRecognizerDelegate {
    enum Mode { case topSync, hero }
    let mode: Mode
    var syncEnabled = false
    var onTracking: (Bool) -> Void = { _ in }
    var onCommit: () -> Void = {}
    weak var pressLock: CarouselPressLock?
    weak var hold: NowayHeroHold?
    var canPage = false
    var holdTarget: (CGPoint) -> NowayHeroHold.Target? = { _ in nil }
    var canStartHold: (NowayHeroHold.Target) -> Bool = { _ in false }
    var onHold: () -> Void = {}
    var onHeroDrag: (CGFloat) -> Void = { _ in }
    var onHeroFinish: (CGFloat, CGFloat, Bool) -> Void = { _, _, _ in }
    private weak var installedScroll: UIScrollView?
    private var recognizer: UIGestureRecognizer?
    private var touchObserver: CarouselPressObserver?

    init(mode: Mode) {
        self.mode = mode
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { return nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { detach() } else { attach() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attach()
    }

    private func attach() {
        guard let scroll = enclosingScroll, scroll !== installedScroll else { return }
        detach()
        let gesture: UIGestureRecognizer
        switch mode {
        case .topSync:
            gesture = GalleryTopTouch(
                canStart: { [weak self] in self?.syncEnabled == true },
                onTracking: { [weak self] in self?.onTracking($0) },
                onCommit: { [weak self] in self?.onCommit() })
            scroll.panGestureRecognizer.addTarget(self, action: #selector(observeNativePan(_:)))
        case .hero:
            gesture = HeroHorizontalTouch(
                onDrag: { [weak self] in self?.onHeroDrag($0) },
                onFinish: { [weak self] in self?.onHeroFinish($0, $1, $2) })
            let observer = CarouselPressObserver { [weak self] in self?.pressLock }
            observer.onDown = { [weak self] touch in
                guard let self, let candidate = self.holdTarget(touch.location(in: self)) else { return }
                self.hold?.arm(candidate, canStart: { [weak self] in
                    self?.canStartHold(candidate) == true
                }, onStart: { [weak self] in
                    self?.pressLock?.trace.cancel()  // release after a recognized hold is not a tap
                    self?.onHold()
                })
            }
            observer.onEnd = { [weak self] in self?.hold?.cancel() }
            observer.delegate = self
            observer.cancelsTouchesInView = false
            observer.delaysTouchesBegan = false
            observer.delaysTouchesEnded = false
            scroll.addGestureRecognizer(observer)
            touchObserver = observer
        }
        gesture.delegate = self
        gesture.cancelsTouchesInView = mode == .hero
        gesture.delaysTouchesBegan = false
        gesture.delaysTouchesEnded = false
        scroll.addGestureRecognizer(gesture)
        installedScroll = scroll
        recognizer = gesture
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard mode == .hero else { return true }
        if gestureRecognizer is HeroHorizontalTouch, !canPage { return false }
        return bounds.contains(touch.location(in: self))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        gestureRecognizer is HeroHorizontalTouch && other === installedScroll?.panGestureRecognizer
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(gestureRecognizer is HeroHorizontalTouch) || other !== installedScroll?.panGestureRecognizer
    }

    private func detach() {
        if mode == .topSync { installedScroll?.panGestureRecognizer.removeTarget(self, action: #selector(observeNativePan(_:))) }
        if let recognizer { installedScroll?.removeGestureRecognizer(recognizer) }
        if let touchObserver {
            hold?.cancel()
            installedScroll?.removeGestureRecognizer(touchObserver)
        }
        recognizer = nil
        touchObserver = nil
        installedScroll = nil
    }

    @objc private func observeNativePan(_ pan: UIPanGestureRecognizer) {
        (recognizer as? GalleryTopTouch)?.nativePanChanged(pan.state)
        #if DEBUG
        guard let scroll = installedScroll, pan.state != .changed else { return }
        let offset = Int((scroll.contentOffset.y + scroll.adjustedContentInset.top).rounded())
        galleryPanLog.notice("native y-pan state=\(pan.state.rawValue, privacy: .public) offset=\(offset, privacy: .public)")
        #endif
    }

    private var enclosingScroll: UIScrollView? {
        var node = superview
        while let view = node {
            if let scroll = view as? UIScrollView { return scroll }
            node = view.superview
        }
        return nil
    }
}

#if DEBUG
private let galleryPanLog = Logger(subsystem: "com.wtf403.parallax", category: "GalleryPan")
#endif

/// A touch observer, not a pan. It never recognizes a gesture, delays a
/// recognizer, or cancels a tap. UIKit moves the scroll view normally.
private final class GalleryTopTouch: UIGestureRecognizer {
    private let canStart: () -> Bool
    private let onTracking: (Bool) -> Void
    private let onCommit: () -> Void
    private weak var activeTouch: UITouch?
    private var origin = CGPoint.zero
    private var decision: GalleryTopPullDecision?
    private var releaseBounce: Task<Void, Never>?
    private var releaseDecision: GalleryTopPullDecision?
    private var wasRevealing = false

    init(canStart: @escaping () -> Bool, onTracking: @escaping (Bool) -> Void,
         onCommit: @escaping () -> Void) {
        self.canStart = canStart
        self.onTracking = onTracking
        self.onCommit = onCommit
        super.init(target: nil, action: nil)
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    private var scrollOffset: CGFloat {
        guard let scroll = view as? UIScrollView else { return .infinity }
        return scroll.contentOffset.y + scroll.adjustedContentInset.top
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if activeTouch == nil { cancelRelease() }
        let start = scrollOffset
        guard canStart(), abs(start) <= 1, activeTouch == nil,
              touches.count == 1, let touch = touches.first else { finish(); return }
        activeTouch = touch
        origin = touch.location(in: nil)
        decision = GalleryTopPullDecision(startOffset: start)
        #if DEBUG
        galleryPanLog.notice("sync touch began at native top")
        #endif
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard canStart(), let activeTouch, touches.contains(activeTouch) else { finish(); return }
        for touch in event.coalescedTouches(for: activeTouch) ?? [activeTouch] { update(touch: touch) }
        decision?.observeOverscroll(max(0, -scrollOffset))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard canStart(), let activeTouch, touches.contains(activeTouch) else { finish(); return }
        update(touch: activeTouch)
        decision?.observeOverscroll(max(0, -scrollOffset))
        if let decision, decision.canFinishPull {
            releaseDecision = decision
            // UIKit may deliver the final pan action after touchesEnded. Check
            // again off the current event, without issuing a second sync.
            releaseBounce = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.commitIfReady()
                // Keep the hint alive during the first frames of the bounce.
                // The measured card gap still gates every visible frame.
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                self.cancelRelease()
            }
            self.activeTouch = nil
            self.decision = nil
            state = .failed
        } else {
            finish()
        }
    }

    func nativePanChanged(_ panState: UIGestureRecognizer.State) {
        switch panState {
        case .began, .changed, .ended:
            let gap = max(0, -scrollOffset)
            decision?.observeOverscroll(gap)
            releaseDecision?.observeOverscroll(gap)
            if panState == .ended { commitIfReady() }
        case .cancelled, .failed:
            finish()
        default: break
        }
    }

    private func commitIfReady() {
        guard canStart(), releaseDecision?.commits(overscroll: max(0, -scrollOffset)) == true else { return }
        releaseDecision = nil
        onCommit()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish() }

    override func reset() {
        super.reset()
        clearTouch()
        if releaseBounce == nil { hideHint() }
    }

    private func update(touch: UITouch) {
        let point = touch.location(in: nil)
        decision?.move(x: point.x - origin.x, y: point.y - origin.y)
        let showing = decision?.reveals == true
        if showing != wasRevealing { wasRevealing = showing; onTracking(showing) }
    }

    private func clearTouch() {
        activeTouch = nil
        decision = nil
    }

    private func hideHint() {
        if wasRevealing { wasRevealing = false; onTracking(false) }
    }

    private func cancelRelease() {
        releaseBounce?.cancel()
        releaseBounce = nil
        releaseDecision = nil
        hideHint()
    }

    private func finish() {
        cancelRelease()
        clearTouch()
        state = .failed
    }
}

/// Kept outside SwiftUI view state updates: read synchronously when Button
/// decides to activate, even if its touch end precedes scroll-phase cleanup.
@MainActor
private final class CarouselPressLock {
    var trace = CarouselPressTrace()
}

/// A passive touch observer separate from axis recognition. The axis gate can
/// fail as soon as the horizontal scroller wins, but this observer must retain
/// the entire trace, including fast out-and-back motion and cancellation.
private final class CarouselPressObserver: UIGestureRecognizer {
    private let lock: () -> CarouselPressLock?
    private weak var activeTouch: UITouch?
    private var origin = CGPoint.zero
    var onDown: (UITouch) -> Void = { _ in }
    var onEnd: () -> Void = {}
    /// Where the current press began, in this host view's coordinates, so a
    /// hold menu can open at the finger. Nil between presses.
    var pressedPoint: CGPoint?

    init(lock: @escaping () -> CarouselPressLock?) {
        self.lock = lock
        super.init(target: nil, action: nil)
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard activeTouch == nil, touches.count == 1, let touch = touches.first else {
            lock()?.trace.cancel()
            onEnd()
            state = .failed
            return
        }
        activeTouch = touch
        origin = touch.location(in: nil)
        pressedPoint = touch.location(in: self.view)
        lock()?.trace.begin()
        onDown(touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        for touch in event.coalescedTouches(for: activeTouch) ?? [activeTouch] { record(touch) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let activeTouch, touches.contains(activeTouch) { record(activeTouch) }
        pressedPoint = nil
        onEnd()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        pressedPoint = nil
        lock()?.trace.cancel()
        onEnd()
        state = .failed
    }

    override func reset() {
        super.reset()
        pressedPoint = nil
        onEnd()
        activeTouch = nil
        // Intentionally keep the drag veto until the next fresh touch begins.
    }

    private func record(_ touch: UITouch) {
        let point = touch.location(in: nil)
        // Once the dwell fires, trace is already vetoed to suppress a
        // following Button action. Only motion itself cancels a live hold.
        var movement = CarouselPressTrace()
        movement.move(x: point.x - origin.x, y: point.y - origin.y)
        if !movement.allowsActivation {
            lock()?.trace.cancel()
            onEnd()
        }
    }
}

/// The only active hero recognizer. Vertical intent fails here, letting
/// the gallery's original UIScrollView pan own the same touch and momentum.
private final class HeroHorizontalTouch: UIGestureRecognizer {
    private let onDrag: (CGFloat) -> Void
    private let onFinish: (CGFloat, CGFloat, Bool) -> Void
    private weak var trackedTouch: UITouch?
    private var origin = CGPoint.zero
    private var recent: [(time: TimeInterval, x: CGFloat)] = []

    init(onDrag: @escaping (CGFloat) -> Void, onFinish: @escaping (CGFloat, CGFloat, Bool) -> Void) {
        self.onDrag = onDrag
        self.onFinish = onFinish
        super.init(target: nil, action: nil)
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        // The native pan explicitly waits for our verdict; no other recognizer
        // needs to veto an undecided direction before that point.
        if preventingGestureRecognizer === (view as? UIScrollView)?.panGestureRecognizer { return false }
        return super.canBePrevented(by: preventingGestureRecognizer)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, touches.count == 1, let touch = touches.first else { cancel(); return }
        trackedTouch = touch
        origin = touch.location(in: nil)
        record(touch, translation: 0)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        let p = touch.location(in: nil)
        let dx = p.x - origin.x, dy = p.y - origin.y
        record(touch, translation: dx)
        switch state {
        case .possible:
            switch GalleryHeroLayout.initialAxis(dx: dx, dy: dy) {
            case .pending: return
            case .vertical:
                #if DEBUG
                galleryPanLog.notice("hero route=vertical, passing to native pan")
                #endif
                state = .failed
                return
            case .horizontal:
                #if DEBUG
                galleryPanLog.notice("hero route=horizontal, vertical pan blocked")
                #endif
                state = .began
            }
        case .began, .changed: state = .changed
        default: return
        }
        onDrag(dx)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = trackedTouch, touches.contains(touch),
              state == .began || state == .changed else { state = .failed; return }
        let x = touch.location(in: nil).x - origin.x
        record(touch, translation: x)
        let first = recent.first
        let dt = touch.timestamp - (first?.time ?? touch.timestamp)
        let velocity = dt >= 0.01 ? (x - (first?.x ?? x)) / CGFloat(dt) : 0
        state = .ended
        onFinish(x, velocity, false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { cancel() }

    override func reset() {
        super.reset()
        trackedTouch = nil
        recent.removeAll(keepingCapacity: true)
    }

    private func cancel() {
        if state == .began || state == .changed {
            state = .cancelled
            onFinish(0, 0, true)
        } else { state = .failed }
    }

    private func record(_ touch: UITouch, translation: CGFloat) {
        recent.append((touch.timestamp, translation))
        recent.removeAll { touch.timestamp - $0.time > 0.105 }
    }
}

/// Resolve both bounds in one coordinate space, rather than estimating
/// the logo position from an inset or a screenshot.
private struct GallerySyncLayoutKey: PreferenceKey {
    enum Slot: Hashable { case header, cards }
    typealias Value = [Slot: Anchor<CGRect>]
    static var defaultValue: Value { [:] }
    static func reduce(value: inout Value, nextValue: () -> Value) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct GalleryScrollMetrics: Equatable {
    var offset: CGFloat = 0
    var bottomPull: CGFloat = 0
    var contentHeight: CGFloat = 0
    var viewportHeight: CGFloat = 0
}

/// Shared posters keep a revisited or prefetched page from decoding its cover again.
@MainActor
enum NowayCoverImages {
    static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    static var pending: [URL: Task<UIImage?, Never>] = [:]

    static func image(for memory: NowayMemory, prefersVideoFrame: Bool = false) async -> UIImage? {
        let key = prefersVideoFrame ? memory.video : (memory.cover ?? memory.video)
        if let image = cache.object(forKey: key as NSURL) { return image }
        if let task = pending[key] { return await task.value }
        let task = Task<UIImage?, Never> {
            if !prefersVideoFrame, let cover = memory.cover, let image = UIImage(contentsOfFile: cover.path) {
                return image
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: memory.video))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 540, height: 1170)
            if prefersVideoFrame {
                // Default clean aperture + preferred transform matches the
                // player's presentation rather than an independently cropped poster.
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 8)
            }
            if let frame = try? await generator.image(at: .zero) {
                return UIImage(cgImage: frame.image)
            }
            return prefersVideoFrame ? memory.cover.flatMap { UIImage(contentsOfFile: $0.path) } : nil
        }
        pending[key] = task
        let image = await task.value
        pending[key] = nil
        if let image {
            cache.setObject(image, forKey: key as NSURL,
                            cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        }
        return image
    }
}

struct NowayCover: View {
    let memory: NowayMemory
    var prefersVideoFrame = false
    @State private var image: UIImage?

    private var cachedImage: UIImage? {
        let key = prefersVideoFrame ? memory.video : (memory.cover ?? memory.video)
        return image ?? NowayCoverImages.cache.object(forKey: key as NSURL)
    }

    var body: some View {
        GeometryReader { geometry in
            if let image = cachedImage {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            } else {
                Rectangle().fill(.white.opacity(0.09))
            }
        }
        .task(id: memory.id) {
            let image = await NowayCoverImages.image(for: memory, prefersVideoFrame: prefersVideoFrame)
            guard !Task.isCancelled else { return }
            self.image = image
        }
    }
}

struct NowayLoop: UIViewRepresentable {
    let url: URL
    var gravity: AVLayerVideoGravity = .resizeAspectFill
    /// The carousel may play one item with audio, then enters a muted loop.
    var claimFirstPass: (@escaping () -> Void) -> Bool
    @Environment(\.scenePhase) private var scenePhase

    final class PlayerSurface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        let player = AVQueuePlayer()
        var looper: AVPlayerLooper?
        var url: URL?
        var sceneActive = false
        var readyObservation: NSKeyValueObservation?
        var endObservation: NSObjectProtocol?

        func removeEndObservation() {
            if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
            endObservation = nil
        }

        func updatePlayback() {
            if sceneActive, window != nil, url != nil { player.play() }
            else { player.pause() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { player.isMuted = true }
            updatePlayback()
        }

        func beginOnePass(url: URL) {
            // There is NO second item in the queue. Even a delayed end callback
            // or a sub-250 ms clip cannot replay its first samples audibly.
            let first = AVPlayerItem(url: url)
            player.actionAtItemEnd = .pause
            player.insert(first, after: nil)
            endObservation = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: first, queue: .main
            ) { [weak self, weak first] _ in
                MainActor.assumeIsolated {
                    guard let self, let first, self.player.currentItem === first else { return }
                    self.player.isMuted = true
                    self.removeEndObservation()
                    self.player.removeAllItems()
                    self.beginLoop(url: url)
                    self.updatePlayback()
                }
            }
        }

        func beginLoop(url: URL) {
            player.actionAtItemEnd = .advance
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        }
    }

    func makeUIView(context: Context) -> PlayerSurface {
        let surface = PlayerSurface()
        surface.backgroundColor = .clear
        surface.playerLayer.player = surface.player
        surface.player.isMuted = true
        return surface
    }

    func updateUIView(_ surface: PlayerSurface, context: Context) {
        surface.playerLayer.videoGravity = gravity
        surface.sceneActive = scenePhase == .active
        if !surface.sceneActive { surface.player.isMuted = true }
        guard surface.url != url else {
            surface.updatePlayback()
            return
        }
        surface.readyObservation?.invalidate()
        surface.readyObservation = nil
        surface.removeEndObservation()
        surface.looper?.disableLooping()
        surface.looper = nil
        surface.player.removeAllItems()
        surface.url = url
        let granted = surface.sceneActive && claimFirstPass { [weak surface] in
            surface?.player.isMuted = true
        }
        surface.player.isMuted = !granted
        surface.player.volume = 1
        if granted { surface.beginOnePass(url: url) }
        else { surface.beginLoop(url: url) }
        // Stay hidden until the first frame is actually on screen, so the
        // cover underneath never flashes black while the player warms up.
        surface.playerLayer.opacity = 0
        surface.updatePlayback()
        // `.initial` matters: a short bundled clip can become ready between
        // play() and the observation being installed, and a `.new`-only
        // observation would then never fire, leaving the loop invisible.
        surface.readyObservation = surface.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak surface] _, change in
            guard change.newValue == true else { return }
            MainActor.assumeIsolated {
                guard let surface, surface.playerLayer.isReadyForDisplay else { return }
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.2)
                surface.playerLayer.opacity = 1
                CATransaction.commit()
            }
        }
    }

    static func dismantleUIView(_ surface: PlayerSurface, coordinator: ()) {
        surface.readyObservation?.invalidate()
        surface.readyObservation = nil
        surface.removeEndObservation()
        surface.player.isMuted = true
        surface.player.pause()
        surface.looper?.disableLooping()
        surface.player.removeAllItems()
        surface.playerLayer.player = nil
    }
}

/// One viewer owns chrome for every renderer. Scrolling invalidates the current
/// reveal and settling does not present a new one. Timeouts never control playback.
@MainActor @Observable
private final class NowayFeedChrome {
    enum Mode {
        case hidden, cameraOnly, pausedControls
        var duration: Duration? {
            switch self {
            case .hidden: nil
            case .cameraOnly: .seconds(2)
            case .pausedControls: .seconds(1)
            }
        }
    }
    private(set) var mode: Mode = .hidden
    private(set) var hideTicket: UInt64?
    private var generation: UInt64 = 0
    private var presented = false
    private var active = false
    private var moving = false
    private var needsIntro = false

    func enter(foreground: Bool) {
        guard !presented else { return }
        presented = true
        needsIntro = true
        sceneActive(foreground)
    }

    func sceneActive(_ value: Bool) {
        active = value
        if !value {
            moving = false
            hide()
        } else if presented && needsIntro {
            needsIntro = false
            show(.cameraOnly)
        }
    }

    func leave() {
        presented = false
        active = false
        moving = false
        needsIntro = false
        hide()
    }

    func setMoving(_ value: Bool) {
        moving = value
        if value { hide() }
    }

    /// Pausing by tapping the surface reveals all controls for one second;
    /// taps on an already-paused surface renew the reveal but never resume.
    func surfaceTap(isPlaying: Bool) -> Bool {
        guard presented && active && !moving else { return false }
        show(.pausedControls)
        return isPlaying
    }

    /// Returns whether the button's playback action should run.
    func explicitPlayback(isPlaying: Bool) -> Bool {
        guard presented && active && !moving && mode == .pausedControls else { return false }
        if isPlaying { show(.pausedControls) } else { hide() }
        return true
    }

    func refreshPausedControls() {
        if presented && active && !moving && mode == .pausedControls { show(.pausedControls) }
    }

    func hide() {
        hideTicket = nil
        mode = .hidden
    }

    func expire(_ ticket: UInt64) {
        guard hideTicket == ticket else { return }
        hide()
    }

    private func show(_ newMode: Mode) {
        generation &+= 1
        hideTicket = generation
        mode = newMode
    }
}

private struct FeedChromeVisibility: ViewModifier {
    let visible: Bool
    func body(content: Content) -> some View {
        content.opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

private struct NowayViewer: View {
    let memories: [NowayMemory]
    /// The card opened from the gallery; swipes change selection in place.
    let startAt: URL
    @State var selection: URL?
    let favorites: Set<String>
    let toggleFavorite: (NowayMemory) -> Void
    /// Removes a clip; nil where there is nothing to remove into (a preview).
    var removeMemory: ((NowayMemory) async -> Bool)? = nil
    var archiveTarget: (NowayMemory) -> RemovalTarget? = { _ in nil }
    /// Called once the viewer has fully left the screen, after its dismissal
    /// animation finished, so the gallery can take scrolls again.
    var onDismissed: () -> Void = {}
    @Environment(\.scenePhase) private var scenePhase
    @State private var headTracking = FeedHeadTrackingChoice(
        defaultEnabled: NowayPreferences.headTrackingEnabled,
        cameraAuthorized: AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
    @State private var cameraNotice: CameraNotice?

    private enum CameraNotice: Equatable {
        case noDepth, unsupported, denied, restricted

        var title: String {
            switch self {
            case .noDepth, .unsupported: NowayLocalized("Camera parallax unavailable")
            case .denied, .restricted: NowayLocalized("Camera access needed")
            }
        }

        var message: String {
            switch self {
            case .noDepth: NowayLocalized("This video has no spatial data.")
            case .unsupported: NowayLocalized("Front-camera head tracking is unavailable on this device.")
            case .denied: NowayLocalized("Allow camera access in Settings to use head tracking.")
            case .restricted: NowayLocalized("Camera access is restricted on this device.")
            }
        }
    }

    private func spatial(_ memory: NowayMemory) -> Bool {
        memory.depth != nil || memory.splat?.spatialDirectory != nil
    }

    private func usesHeadTracking(_ memory: NowayMemory) -> Bool {
        headTracking.usesCamera(spatial: spatial(memory), frontFaceSupported: ARFaceTrackingConfiguration.isSupported,
                                foreground: scenePhase == .active && locationTarget == nil && memory.id == selection,
                                authorized: AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
    }

    private func toggleCamera(for memory: NowayMemory) {
        guard selection == memory.id, scenePhase == .active else { return }
        guard spatial(memory) else { cameraNotice = .noDepth; return }
        guard ARFaceTrackingConfiguration.isSupported else { cameraNotice = .unsupported; return }
        if headTracking.optedIn { headTracking.turnOff(); return }
        guard headTracking.pending == nil else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            // No async hop once Camera access was already granted (often from
            // recording). The tap immediately reaches the active spatial model.
            let token = headTracking.beginEnable()
            headTracking.finishEnable(token, authorized: true)
        case .notDetermined:
            let token = headTracking.beginEnable()
            Task { @MainActor in
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                guard selection == memory.id, headTracking.finishEnable(token, authorized: allowed) else { return }
                if !allowed { cameraNotice = .denied }
            }
        case .restricted: cameraNotice = .restricted
        case .denied: cameraNotice = .denied
        @unknown default: cameraNotice = .restricted
        }
    }

    private var spatialExample: NowayMemory? {
        guard ARFaceTrackingConfiguration.isSupported else { return nil }
        return memories.first(where: spatial)
    }

    private func cameraButton(for memory: NowayMemory) -> some View {
        let eligible = spatial(memory) && ARFaceTrackingConfiguration.isSupported
        let on = eligible && headTracking.optedIn
            && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        let hint = !spatial(memory) ? "This video has no spatial data."
            : !ARFaceTrackingConfiguration.isSupported ? "Front-camera head tracking is unavailable on this device."
            : "Turn camera parallax on or off for this feed."
        return Button {
            toggleCamera(for: memory)
            chrome.refreshPausedControls()
        } label: {
            Label(NowayLocalized("Effects"), systemImage: on ? "video.fill" : "video.slash")
                .labelStyle(.titleAndIcon)
                .font(.body.weight(.semibold))
                .padding(.horizontal, 6)
                .frame(minHeight: 32)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .disabled(headTracking.pending != nil)
        .accessibilityLabel(NowayLocalized("Camera parallax"))
        .accessibilityValue(NowayLocalized(!eligible ? "Unavailable" : on ? "On" : "Off"))
        .accessibilityHint(NowayLocalized(hint))
        .accessibilityIdentifier("noway.viewer.cameraParallax")
    }

    @State private var locationTarget: NowayMemory?
    /// The clip waiting for the removal confirmation.
    @State private var removalTarget: RemovalTarget?
    @State private var pageSoftness: CGFloat = 0
    @State private var swipeInProgress = false
    @State private var chrome = NowayFeedChrome()
    /// The viewer's sound choice, shared by every page: muting one clip mutes
    /// the following ones. A viewer always starts unmuted ("Start muted" is a
    /// stored preference only), and reopening the feed creates a new viewer.
    @State private var isMuted = false
    /// Whether the feed pages on by itself once a clip finishes. On by
    /// default; the menu turns it off for the rest of the session.
    @State private var autoScrollEnabled = true
    @AppStorage(NowayCityOverrides.key) private var cityOverrideData = Data()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// The memory's city with a place the person picked taking precedence.
    private func city(for memory: NowayMemory) -> String {
        NowayCityOverrides.decode(cityOverrideData)[memory.stableKey] ?? memory.city
    }

    /// What the viewer's header says under the clip: its chosen or known
    /// place, or "Unknown" instead of hiding the line.
    private func locationLabel(for memory: NowayMemory) -> String {
        let city = city(for: memory)
        return city.isEmpty ? NowayLocalized("Unknown") : city
    }

    private func toggleMute() {
        isMuted.toggle()
    }

    /// Pages to the next memory, keeping the feed going for auto scroll.
    private func advance(from memory: NowayMemory?) {
        guard let memory, memory.id == selection,
              let index = memories.firstIndex(where: { $0.id == memory.id }),
              index + 1 < memories.count else { return }
        chrome.hide()
        selection = memories[index + 1].id
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(memories) { memory in
                        NowayViewerPage(memory: memory, isSelection: selection == memory.id,
                                        cameraAllowed: usesHeadTracking(memory),
                                        swipeSoftness: swipeInProgress && !reduceMotion && !reduceTransparency
                                            ? pageSoftness : 0,
                                        chrome: chrome,
                                        isMuted: $isMuted, toggleMute: toggleMute,
                                        onClipFinished: {
                                            guard autoScrollEnabled else { return }
                                            advance(from: memory)
                                        })
                            .containerRelativeFrame([.horizontal, .vertical])
                            .clipped()
                            .id(memory.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $selection)
            .scrollIndicators(.hidden)
            .ignoresSafeArea()
            .background(.black)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                guard !reduceMotion, !reduceTransparency else { return 0 }
                return FeedSwipeSoftness.amount(offset: geometry.contentOffset.y + geometry.contentInsets.top,
                                                pageHeight: geometry.containerSize.height, pageCount: memories.count)
            } action: { _, amount in
                pageSoftness = amount
            }
            .onScrollPhaseChange { _, phase in
                // Let an interrupted snap retain its current blur while the
                // finger settles back onto the screen, without blurring autoscroll.
                swipeInProgress = phase == .tracking || phase == .interacting || phase == .decelerating
                // Tracking also happens on an ordinary tap; hide only once the view moves.
                if phase == .idle {
                    chrome.setMoving(false)
                } else if phase != .tracking {
                    chrome.setMoving(true)
                }
            }
            .task(id: selection) {
                guard let index = memories.firstIndex(where: { $0.id == selection }) else { return }
                for offset in [0, 1, -1, 2] {
                    guard !Task.isCancelled else { return }
                    let neighbor = index + offset
                    guard memories.indices.contains(neighbor) else { continue }
                    _ = await NowayCoverImages.image(for: memories[neighbor])
                }
            }
            .task(id: memories.map(\.id)) {
                guard memories.first?.id != startAt,
                      memories.contains(where: { $0.id == startAt }) else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scroll.scrollTo(startAt, anchor: .center)
            }
            .overlay(alignment: .top) {
                if let memory = memories.first(where: { $0.id == selection }) {
                    VStack(spacing: 2) {
                        HStack(spacing: 3) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.caption2)
                            Text(locationLabel(for: memory))
                        }
                        .font(.subheadline.weight(.semibold))
                        if let captureDate = memory.captureDate {
                            Text(captureDate, format: .dateTime.month(.wide).day().year()).font(.caption)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 72)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .modifier(FeedChromeVisibility(visible: chrome.mode == .pausedControls))
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.backward").frame(width: 24, height: 24)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(NowayLocalized("Back to gallery"))
                .accessibilityIdentifier("noway.viewer.back")
                .padding(.leading, 18)
                .modifier(FeedChromeVisibility(visible: chrome.mode == .pausedControls))
            }
            .overlay(alignment: .topTrailing) {
                if let memory = memories.first(where: { $0.id == selection }) {
                    HStack(spacing: 10) {
                        // One share action only, inside the menu, so the top
                        // bar never shows the same icon twice.
                        Menu {
                            let favorited = favorites.contains(memory.stableKey)
                            Button {
                                toggleFavorite(memory)
                            } label: {
                                Label(NowayLocalized(favorited ? "Remove from favorites" : "Add to favorites"),
                                      systemImage: favorited ? "heart.fill" : "heart")
                            }
                            ShareLink(item: memory.video) {
                                Label(NowayLocalized("Share"), systemImage: "square.and.arrow.up")
                            }
                            Button {
                                locationTarget = memory
                            } label: {
                                Label(NowayLocalized("Change location"), systemImage: "mappin.and.ellipse")
                            }
                            Button {
                                autoScrollEnabled.toggle()
                            } label: {
                                Label(NowayLocalized(autoScrollEnabled ? "Turn off auto scroll" : "Turn on auto scroll"),
                                      systemImage: autoScrollEnabled ? "arrow.down.circle.fill" : "arrow.down.circle")
                            }
                            if let target = archiveTarget(memory) {
                                Button {
                                    removalTarget = target
                                } label: {
                                    Label(NowayLocalized("Archive video"), systemImage: "archivebox")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 24, height: 24)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .accessibilityLabel(NowayLocalized("Video actions"))
                    }
                    .padding(.trailing, 18)
                    .modifier(FeedChromeVisibility(visible: chrome.mode == .pausedControls))
                }
            }
            // Outside the cropped page: the toggle stays reachable even on a
            // wide video, and never competes with the center playback gesture.
            .overlay(alignment: .bottom) {
                if let memory = memories.first(where: { $0.id == selection }) {
                    cameraButton(for: memory)
                        .padding(.bottom, 12)
                        .modifier(FeedChromeVisibility(visible: chrome.mode != .hidden))
                }
            }
            .alert(cameraNotice?.title ?? NowayLocalized("Camera parallax"), isPresented: Binding(
                get: { cameraNotice != nil }, set: { if !$0 { cameraNotice = nil } }),
                presenting: cameraNotice
            ) { notice in
                if notice == .noDepth, let example = spatialExample {
                    Button(NowayLocalized("Show a spatial video")) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                            chrome.hide()
                            selection = example.id
                        }
                    }
                } else if notice == .denied {
                    Button(NowayLocalized("Open Settings")) { NowayPreferences.openSystemSettings() }
                }
                Button(NowayLocalized("OK"), role: .cancel) { }
            } message: { notice in Text(notice.message) }
            .overlay(alignment: .bottomTrailing) {
                if let memory = memories.first(where: { $0.id == selection }), memory.isMockResult {
                    NowayText(memory.isPrivatePassthrough ? "Mock MP4" : "Mock scene")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: .capsule)
                        .padding(18)
                        .accessibilityLabel(memory.isPrivatePassthrough
                            ? NowayLocalized("Mock MP4: the original video passed through without spatial processing")
                            : NowayLocalized("Mock scene from the local sample server"))
                }
            }
            .preferredColorScheme(.dark)
            .onAppear { chrome.enter(foreground: scenePhase == .active) }
            .task(id: chrome.hideTicket) { [ticket = chrome.hideTicket, delay = chrome.mode.duration] in
                guard let ticket, let delay else { return }
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { chrome.expire(ticket) }
            }
            .onChange(of: scenePhase) { _, phase in
                chrome.sceneActive(phase == .active)
                if phase == .background { headTracking.cancelRequest() }
                if phase == .active && AVCaptureDevice.authorizationStatus(for: .video) != .authorized
                    && headTracking.pending == nil { headTracking.turnOff() }
            }
            .onChange(of: selection) { _, _ in
                headTracking.cancelRequest()
                // A lazy pager can report intermediate selections while positioning
                // the opening card. Only real scrolling or an explicit advance
                // should cancel the camera-only intro.
                if chrome.mode == .pausedControls { chrome.hide() }
            }
            .sheet(item: $locationTarget) { memory in
                NowayLocationEditor(city: city(for: memory)) { city in
                    cityOverrideData = NowayCityOverrides.set(city, for: memory.stableKey, in: cityOverrideData)
                }
                .presentationBackground(.thinMaterial)
            }
            .modifier(RemovalConfirmation(target: $removalTarget) { target in
                guard let memory = memories.first(where: { $0.stableKey == target.key }),
                      let removeMemory, await removeMemory(memory) else { return false }
                // Leave the feed if the removed clip was the page on screen;
                // the gallery no longer lists it.
                if selection == memory.id {
                    // Let the confirmation close first: dismissing the cover
                    // while its dialog is still animating drops the animation.
                    try? await Task.sleep(for: .milliseconds(350))
                    dismiss()
                }
                return true
            })
            .onDisappear { chrome.leave(); headTracking.turnOff(); onDismissed() }
        }
        // All entry points use a regular cover: leave gestures to the feed's
        // vertical pager and close only through the explicit Back action.
        .interactiveDismissDisabled()
    }

}

/// An independent live effect inside each video page. UIKit can soften
/// AVPlayerLayer and Metal content without making either renderer draw into
/// a SwiftUI snapshot. The effect does not participate in hit-testing.
private struct NowayFeedVideoBlur: UIViewRepresentable {
    let amount: CGFloat

    final class Surface: UIVisualEffectView {
        private var scrubber: UIViewPropertyAnimator?
        private let edgeMask = EdgeMask()

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0,
                  edgeMask.frame != bounds || mask == nil else { return }
            edgeMask.frame = bounds
            edgeMask.gradient.colors = FeedSwipeSoftness.edgeMaskOpacities.map {
                UIColor.black.withAlphaComponent($0).cgColor
            }
            edgeMask.gradient.locations = FeedSwipeSoftness.edgeMaskLocations(pageHeight: bounds.height)
                .map { NSNumber(value: Double($0)) }
            // The effect copies its mask. Update that copy when the page resizes.
            mask = edgeMask
        }

        func soften(_ amount: CGFloat) {
            if scrubber == nil {
                let animator = UIViewPropertyAnimator(duration: 1, curve: .linear) { [weak self] in
                    self?.effect = UIBlurEffect(style: .systemUltraThinMaterial)
                }
                animator.pausesOnCompletion = true
                animator.startAnimation()
                animator.pauseAnimation()
                scrubber = animator
            }
            // A small fraction is sufficient for readable motion without
            // washing out the entire clip. Never alpha-blend a blur view.
            scrubber?.fractionComplete = amount * 0.42
        }

        func clear() {
            scrubber?.stopAnimation(true)
            scrubber = nil
            effect = nil
        }
    }

    final class EdgeMask: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var gradient: CAGradientLayer { layer as! CAGradientLayer }

        init() {
            super.init(frame: .zero)
            gradient.startPoint = CGPoint(x: 0.5, y: 0)
            gradient.endPoint = CGPoint(x: 0.5, y: 1)
        }

        required init?(coder: NSCoder) { nil }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface(effect: nil)
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.soften(amount)
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.clear()
    }
}

private struct NowayFeedViewportKey: EnvironmentKey {
    static let defaultValue: CGSize? = nil
}

private extension EnvironmentValues {
    var nowayFeedViewport: CGSize? {
        get { self[NowayFeedViewportKey.self] }
        set { self[NowayFeedViewportKey.self] = newValue }
    }
}

private struct NowayFeedVideoBlurModifier: ViewModifier {
    let amount: CGFloat
    @Environment(\.nowayFeedViewport) private var viewport

    func body(content: Content) -> some View {
        content.overlay {
            if amount > 0 {
                NowayFeedVideoBlur(amount: amount)
                    // The renderer can extend beyond the page for aspect fill.
                    // Hold the effect exactly to the visible page, not the crop.
                    .frame(width: viewport?.width, height: viewport?.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private extension View {
    func nowayFeedVideoBlur(_ amount: CGFloat) -> some View {
        modifier(NowayFeedVideoBlurModifier(amount: amount))
    }
}

/// One page of the viewer. The clip keeps its own aspect ratio (the manifest's
/// for spatial scenes, the track's for plain movies) and centre-crops into the
/// page, so a vertical clip is never stretched across a taller screen.
private struct NowayViewerPage: View {
    let memory: NowayMemory
    let isSelection: Bool
    let cameraAllowed: Bool
    let swipeSoftness: CGFloat
    let chrome: NowayFeedChrome
    @Binding var isMuted: Bool
    let toggleMute: () -> Void
    /// Called when the clip on this page plays through to its end.
    let onClipFinished: () -> Void
    @State private var measuredAspect: CGFloat?
    @State private var hasPresentedFrame = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var aspect: CGFloat {
        memory.knownAspectRatio ?? measuredAspect ?? 9 / 16
    }

    var body: some View {
        GeometryReader { geometry in
            let size = filledSize(in: geometry.size)
            ZStack {
                Color.black
                // The cover exists before selection and stays above every renderer
                // until a real frame is presented. Blur then dissolves into motion.
                if isSelection {
                    Group {
                        if let depth = memory.depth {
                            NowayDepthMemory(asset: depth, cameraAllowed: cameraAllowed, showsPlaybackControl: true,
                                             swipeSoftness: swipeSoftness,
                                             chrome: chrome,
                                             isMuted: $isMuted, toggleMute: toggleMute,
                                             onClipFinished: onClipFinished,
                                             onFirstFrame: revealVideo)
                        } else if let splat = memory.splat, splat.spatialDirectory != nil {
                            NowaySplatMemory(clip: splat, cameraAllowed: cameraAllowed, showsPlaybackControl: true,
                                             swipeSoftness: swipeSoftness,
                                             chrome: chrome,
                                             isMuted: $isMuted, toggleMute: toggleMute,
                                             onClipFinished: onClipFinished,
                                             onFirstFrame: revealVideo)
                        } else {
                            NowayMovieMemory(url: memory.video, allowsTilt: !memory.isPrivatePassthrough,
                                             showsPlaybackControl: true,
                                             swipeSoftness: swipeSoftness,
                                             chrome: chrome,
                                             isMuted: $isMuted, toggleMute: toggleMute,
                                             onClipFinished: onClipFinished,
                                             onFirstFrame: revealVideo)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .environment(\.nowayFeedViewport, geometry.size)
                }
                NowayCover(memory: memory)
                    .blur(radius: max(isSelection && !reduceMotion ? 14 : 0, swipeSoftness * 9), opaque: true)
                    .scaleEffect(isSelection && !reduceMotion ? 1.04 : 1)
                    .opacity(isSelection && hasPresentedFrame ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .onChange(of: isSelection) { _, _ in
            // Reset without animation so a rapid reverse swipe cannot expose a
            // newly mounted renderer using the previous visit's ready state.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { hasPresentedFrame = false }
        }
        .task(id: memory.id) {
            guard memory.knownAspectRatio == nil, measuredAspect == nil,
                  let track = try? await AVURLAsset(url: memory.video).loadTracks(withMediaType: .video).first,
                  let naturalSize = try? await track.load(.naturalSize),
                  let transform = try? await track.load(.preferredTransform) else { return }
            let presented = naturalSize.applying(transform)
            let width = abs(presented.width), height = abs(presented.height)
            guard width > 1, height > 1, !Task.isCancelled else { return }
            measuredAspect = width / height
        }
    }

    private func revealVideo() {
        guard isSelection, !hasPresentedFrame else { return }
        withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.35)) {
            hasPresentedFrame = true
        }
    }

    /// The smallest rect with `aspect` that still covers the page, so the
    /// viewer stays full-bleed without distorting the clip.
    private func filledSize(in bounds: CGSize) -> CGSize {
        guard bounds.width > 0, bounds.height > 0, aspect > 0 else { return bounds }
        if bounds.width / bounds.height > aspect {
            return CGSize(width: bounds.width, height: bounds.width / aspect)
        }
        return CGSize(width: bounds.height * aspect, height: bounds.height)
    }
}

private struct NowaySplatMemory: View {
    let clip: FeedClip
    let cameraAllowed: Bool
    var showsPlaybackControl = false
    var swipeSoftness: CGFloat = 0
    let chrome: NowayFeedChrome
    @Binding var isMuted: Bool
    let toggleMute: () -> Void
    var onClipFinished: () -> Void = {}
    var onFirstFrame: () -> Void = {}
    @StateObject private var player = SplatVideoPlayer()
    @Environment(\.scenePhase) private var phase
    @State private var hasLoaded = false
    @State private var wasPlaying = false
    /// The spinner appears only after a real wait. A page that warms up in a
    /// few frames would otherwise flash it on every scroll.
    @State private var showsLoading = false

    var body: some View {
        ZStack {
            Group {
                if player.usesDepthVideo {
                    DepthVideoCanvas(model: player.depthPlayback)
                } else {
                    SplatCanvas(player: player)
                }
            }
            .nowayFeedVideoBlur(swipeSoftness)
            if player.error != nil {
                ContentUnavailableView("Parallax unavailable", systemImage: "view.3d")
            } else if !player.ready && showsLoading {
                ProgressView().tint(.white)
            }
            if showsPlaybackControl {
                NowayPlaybackControls(isPlaying: player.isPlaying, isMuted: isMuted,
                                      playbackAvailable: player.ready && player.error == nil,
                                      progress: player.progress,
                                      chrome: chrome,
                                      togglePlayback: player.toggle, toggleMute: toggleMute,
                                      onReachedEnd: onClipFinished)
            }
        }
        .onChange(of: player.hasPresentedFrame) { _, presented in
            if presented { onFirstFrame() }
        }
        .onChange(of: player.depthPlayback.hasPresentedFrame) { _, presented in
            if presented { onFirstFrame() }
        }
        .task(id: player.ready) {
            guard !player.ready else {
                showsLoading = false
                return
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, !player.ready else { return }
            showsLoading = true
        }
        .onChange(of: cameraAllowed) { _, allowed in player.setHeadTrackingEnabled(allowed) }
        .task(id: phase == .background) {
            guard phase != .background else {
                wasPlaying = player.isPlaying
                player.suspend()
                return
            }
            if !hasLoaded {
                hasLoaded = true
                await player.load(clip, cameraAllowed: cameraAllowed)
                // The viewer's sound choice wins over the start-muted default.
                player.setMuted(isMuted)
                if !Task.isCancelled && player.error == nil { await player.start() }
            } else {
                // Coming back from the background: don't reload and reset the
                // sequence, resume the tracker and the previous playback state.
                await player.resumeIfNeeded()
                if wasPlaying && !player.isPlaying { player.toggle() }
                wasPlaying = false
            }
        }
        .onChange(of: player.error) { _, error in
            if error != nil { onFirstFrame() }
        }
        .onChange(of: isMuted) { _, muted in
            player.setMuted(muted)
        }
        .onDisappear { player.stop() }
    }
}

private struct NowayDepthMemory: View {
    let asset: DepthVideoAsset
    let cameraAllowed: Bool
    var showsPlaybackControl = false
    var swipeSoftness: CGFloat = 0
    let chrome: NowayFeedChrome
    @Binding var isMuted: Bool
    let toggleMute: () -> Void
    var onClipFinished: () -> Void = {}
    var onFirstFrame: () -> Void = {}
    @State private var model = DepthVideoPlaybackModel()
    @State private var hasOpened = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if model.renderer == nil || model.error != nil {
                ContentUnavailableView("Parallax unavailable", systemImage: "view.3d")
            } else {
                DepthVideoCanvas(model: model)
                    .aspectRatio(CGFloat(asset.width) / CGFloat(asset.height), contentMode: .fill)
                    .clipped()
                    .nowayFeedVideoBlur(swipeSoftness)
            }
        }
        .overlay {
            if showsPlaybackControl {
                NowayPlaybackControls(isPlaying: model.isPlaying, isMuted: isMuted,
                                      playbackAvailable: model.renderer != nil && model.error == nil,
                                      progress: model.progress,
                                      chrome: chrome,
                                      togglePlayback: model.togglePlayback, toggleMute: toggleMute,
                                      onReachedEnd: onClipFinished)
            }
        }
        .onChange(of: model.hasPresentedFrame) { _, presented in
            if presented { onFirstFrame() }
        }
        .onChange(of: cameraAllowed) { _, allowed in model.setHeadTrackingEnabled(allowed) }
        .task(id: phase == .background) {
            if phase != .background {
                guard !hasOpened else {
                    await model.resumeIfNeeded()
                    return
                }
                hasOpened = true
                await model.open(asset, cameraAllowed: cameraAllowed)
                if !Task.isCancelled && model.error == nil {
                    model.setMuted(isMuted)
                    await model.start()
                }
            } else {
                model.suspend()
            }
        }
        .onChange(of: model.error) { _, error in
            if error != nil { onFirstFrame() }
        }
        .onChange(of: isMuted) { _, muted in
            model.setMuted(muted)
        }
        .onDisappear { model.stop() }
    }
}

/// One plain MP4 page. It used to render through the ambient `NowayLoop`,
/// which is always muted and exposes no player state, so there was nothing
/// for pause or mute controls to drive. This owns a real player instead and
/// reuses the same controls as the spatial and depth pages.
private struct NowayMovieMemory: View {
    let url: URL
    var allowsTilt = true
    var showsPlaybackControl = false
    var swipeSoftness: CGFloat = 0
    let chrome: NowayFeedChrome
    @Binding var isMuted: Bool
    let toggleMute: () -> Void
    var onClipFinished: () -> Void = {}
    var onFirstFrame: () -> Void = {}
    @StateObject private var player = NowayMoviePlayer()
    @Environment(\.scenePhase) private var phase

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            NowayMovieSurface(player: player, onFirstFrame: onFirstFrame)
                .nowayTiltParallax(enabled: allowsTilt && phase == .active && !reduceMotion, inSelectedPlayer: true)
                .nowayFeedVideoBlur(swipeSoftness)
            if showsPlaybackControl {
                NowayPlaybackControls(isPlaying: player.isPlaying, isMuted: isMuted,
                                      progress: player.progress,
                                      chrome: chrome,
                                      togglePlayback: player.toggle, toggleMute: toggleMute,
                                      onReachedEnd: onClipFinished)
            }
        }
        .task(id: url) {
            player.load(url)
            // The viewer's sound choice wins over the start-muted default.
            player.setMuted(isMuted)
            if phase == .active { player.play() }
        }
        .task(id: phase) {
            if phase == .active {
                player.resumeIfNeeded()
            } else {
                player.suspend()
            }
        }
        .onChange(of: isMuted) { _, muted in
            player.setMuted(muted)
        }
        .onDisappear { player.stop() }
    }
}

/// Owns the looping movie behind a plain MP4 page and exposes the state the
/// shared playback controls drive. Like the spatial and depth players, it
/// starts unmuted. The viewer owns the mute state, so pages in one feed share it.
@MainActor
private final class NowayMoviePlayer: ObservableObject {
    let player = AVQueuePlayer()
    private let fadeIn = AudioFadeIn()
    @Published private(set) var isPlaying = true
    /// Playback position from 0 to 1, used to notice the clip reaching its end.
    @Published private(set) var progress = 0.0
    private(set) var isMuted = false
    private var looper: AVPlayerLooper?
    private var url: URL?
    private var timeObserver: Any?
    /// Remembers running playback across backgrounding so an explicit pause
    /// is respected on return.
    private var resumeOnActivate: Bool?

    func load(_ url: URL) {
        guard self.url != url else { return }
        fadeIn.cancel()
        self.url = url
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        player.isMuted = isMuted
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, let duration = self.player.currentItem?.duration.seconds,
                      duration.isFinite, duration > 0, time.seconds.isFinite else { return }
                self.progress = min(1, max(0, time.seconds / duration))
            }
        }
    }

    func play() {
        isPlaying = true
        player.play()
        fadeIn.start(on: [player])
    }

    func pause() {
        isPlaying = false
        fadeIn.cancel()
        player.pause()
    }

    func toggle() {
        isPlaying.toggle()
        if isPlaying {
            player.play()
            fadeIn.start(on: [player])
        } else {
            fadeIn.cancel()
            player.pause()
        }
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        player.isMuted = muted
    }

    func suspend() {
        resumeOnActivate = isPlaying
        player.pause()
    }

    func resumeIfNeeded() {
        guard let remembered = resumeOnActivate else { return }
        resumeOnActivate = nil
        if remembered { play() } else { pause() }
    }

    func stop() {
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        url = nil
        resumeOnActivate = nil
    }
}

/// Hosts the AVPlayerLayer for `NowayMovieMemory`, hidden until the first
/// frame is ready so the cover underneath never flashes black.
private struct NowayMovieSurface: UIViewRepresentable {
    let player: NowayMoviePlayer
    let onFirstFrame: () -> Void

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    @MainActor
    final class Coordinator {
        var readyObservation: NSKeyValueObservation?
        var onFirstFrame: () -> Void = {}
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Surface {
        let surface = Surface()
        context.coordinator.onFirstFrame = onFirstFrame
        let coordinator = context.coordinator
        surface.backgroundColor = .clear
        surface.playerLayer.player = player.player
        surface.playerLayer.videoGravity = .resizeAspectFill
        surface.playerLayer.opacity = 0
        // `.initial` matters: a short clip can become ready between attaching
        // the player and installing the observation.
        context.coordinator.readyObservation = surface.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak surface, weak coordinator] _, change in
            guard change.newValue == true else { return }
            MainActor.assumeIsolated {
                guard let surface, surface.playerLayer.isReadyForDisplay else { return }
                coordinator?.onFirstFrame()
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.2)
                surface.playerLayer.opacity = 1
                CATransaction.commit()
            }
        }
        return surface
    }

    func updateUIView(_ surface: Surface, context: Context) {
        context.coordinator.onFirstFrame = onFirstFrame
        surface.playerLayer.player = player.player
    }

    static func dismantleUIView(_ surface: Surface, coordinator: Coordinator) {
        coordinator.readyObservation?.invalidate()
        coordinator.readyObservation = nil
        surface.playerLayer.player = nil
    }
}

private struct NowayPlaybackControls: View {
    let isPlaying: Bool
    let isMuted: Bool
    var playbackAvailable = true
    /// Playback position from 0 to 1, when the page's player reports one.
    var progress: Double?
    let chrome: NowayFeedChrome
    let togglePlayback: () -> Void
    let toggleMute: () -> Void
    /// Called once when the clip plays through to its end.
    var onReachedEnd: () -> Void = {}

    /// Set once a playthrough has been reported, so the near-end sample and
    /// the wrap back to the start do not both count as one end.
    @State private var reportedEnd = false

    var body: some View {
        ZStack {
            Rectangle().fill(.clear)
                .contentShape(.rect)
                .onTapGesture(perform: tapVideo)
                .accessibilityElement()
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(NowayLocalized(isPlaying ? "Pause video" : "Show video controls"))
                .accessibilityAction { tapVideo() }
            VStack(spacing: 16) {
                control(NowayLocalized(isMuted ? "Unmute video" : "Mute video"),
                        icon: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        size: 18) {
                    toggleMute()
                    chrome.refreshPausedControls()
                }
                control(NowayLocalized(isPlaying ? "Pause video" : "Play video"),
                        icon: isPlaying ? "pause.fill" : "play.fill", size: 52) {
                    if chrome.explicitPlayback(isPlaying: isPlaying) { togglePlayback() }
                }
            }
            .disabled(!playbackAvailable)
            .modifier(FeedChromeVisibility(visible: chrome.mode == .pausedControls))
        }
        // Auto scroll has no end notification to listen to, so a page that
        // runs to its end is detected from the progress falling back to the
        // start (movie loops) or reaching the end.
        .onChange(of: progress ?? 0) { old, new in
            guard isPlaying else { return }
            if new < old - 0.2 {
                // Looped back to the start: a new playthrough begins.
                let shouldReport = !reportedEnd
                reportedEnd = false
                if shouldReport { onReachedEnd() }
            } else if new >= 0.995, !reportedEnd {
                reportedEnd = true
                onReachedEnd()
            }
        }
    }

    private func tapVideo() {
        if chrome.surfaceTap(isPlaying: playbackAvailable && isPlaying) { togglePlayback() }
    }

    private func control(_ label: String, icon: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel(label)
    }
}

/// Identifiable wrapper so a saved URL can drive `.sheet(item:)`.
private struct SavedClip: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// Offered once a processed clip is ready: open the finished video in the
/// viewer, where it can be watched or shared.
private struct NowayShareProcessedSheet: View {
    let memory: NowayMemory
    let onOpen: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                NowayCover(memory: memory)
                    .frame(width: 54, height: 72)
                    .clipShape(.rect(cornerRadius: 14))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    NowayText("Your clip is ready")
                        .font(.headline)
                    HStack(spacing: 3) {
                        Image(systemName: "mappin.and.ellipse")
                        Text(memory.locationLabel)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let captureDate = memory.captureDate {
                        Text(captureDate, format: .dateTime.month(.wide).day().year())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }

            NowayText("Processing finished. The clip is in your gallery.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                dismiss()
                onOpen()
            } label: {
                NowayText("Open")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .tint(.gray)
            .foregroundStyle(.white)
            .accessibilityIdentifier("noway.open.processed")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("noway.share.sheet")
    }
}

private struct NowayProcessingSheet: View {
    let store: NowayProcessingStore
    @State private var opened: NowayMemory?
    @ScaledMetric(relativeTo: .caption) private var cardHeight: CGFloat = 82
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let gap: CGFloat = 14
    private let grabberSpacing: CGFloat = 26

    var body: some View {
        GeometryReader { viewport in
            let stride = cardHeight + gap
            let topInset = grabberSpacing + cardHeight
            let available = max(0, viewport.size.height - topInset)
            let slots = max(1, floor(available / stride))
            let remainder = max(0, available - slots * stride)

            ZStack(alignment: .top) {
                ScrollView {
                    VStack(spacing: 0) {
                        Group(subviews: sheetContent) { rows in
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                row
                                    .visualEffect { [reduceMotion, cardHeight, grabberSpacing] card, geometry in
                                        let y = geometry.frame(in: .named("noway.processing.cards")).minY
                                        let depth = min(1, max(0, (topInset - y) / cardHeight))
                                        // A whole card enters behind the description.
                                        // Its final bounds fit inside the front card.
                                        return card
                                            .scaleEffect(reduceMotion ? 1 : 1 - 0.06 * depth, anchor: .top)
                                            .opacity(1 - max(0, depth - 0.95) / 0.05)
                                            .offset(y: max(grabberSpacing - y, 0))
                                    }
                                    .zIndex(-Double(index))
                                    .padding(.top, gap)
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 18)
                    .padding(.bottom, remainder)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: jobs.map(\.id))
                }
                .coordinateSpace(name: "noway.processing.cards")
                .contentMargins(.top, topInset, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .scrollClipDisabled()

                serverDescription
                    .frame(height: cardHeight)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: .rect(cornerRadius: 18))
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .padding(.horizontal, 18)
                    .padding(.top, grabberSpacing)
                    .zIndex(10_000)
            }
        }
        .tint(.primary)
        .fullScreenCover(item: $opened) { memory in
            NowayViewer(memories: [memory], startAt: memory.id, selection: memory.id,
                        favorites: [], toggleFavorite: { _ in })
        }
    }

    private var serverDescription: some View {
        HStack(spacing: 10) {
            Image(systemName: "server.rack")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                NowayText("Videos are processed on the server")
                    .font(.subheadline.weight(.semibold))
                NowayText("Your clips are prepared remotely, then downloaded to this iPhone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("noway.processing.server")
    }

    @ViewBuilder
    private var sheetContent: some View {
        if let error = store.error {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .frame(height: cardHeight, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
        }
        let status = GalleryProcessingNotice.current(in: store)?.kind
        if status == .sync {
            syncSummary("Syncing", detail: "Refreshing scenes",
                        icon: "arrow.triangle.2.circlepath", identifier: "noway.processing.loading")
        }
        if jobs.isEmpty && status != .sync {
            ContentUnavailableView(NowayLocalized("No clips yet"), systemImage: "arrow.triangle.2.circlepath",
                                   description: NowayText("Recorded clips appear here while they are prepared."))
        } else if !jobs.isEmpty {
            ForEach(jobs) { job in
                NowayProcessingJobCard(job: job, store: store, height: cardHeight) {
                    guard let sceneID = job.sceneID,
                          let scene = store.scenes.first(where: { $0.id == sceneID })
                    else { return }
                    opened = NowayMemory(processed: scene)
                }
            }
        }
    }

    private func syncSummary(_ headline: String, detail: String?, icon: String,
                             identifier: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                NowayText(headline).font(.subheadline.weight(.semibold))
                if let detail {
                    NowayText(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .frame(height: cardHeight, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    /// Running, failed and finished jobs. A finished card stays so its clip
    /// can be opened, until the next refresh drops it from the store.
    private var jobs: [NowayProcessingJob] {
        store.jobs.filter {
            $0.isActive || $0.needsAttention || $0.isReady
        }
    }

}

/// One clip being prepared: a frame from the saved clip, its status and a
/// progress bar. Retry stays available when preparation failed.
private struct NowayProcessingJobCard: View {
    let job: NowayProcessingJob
    let store: NowayProcessingStore
    let height: CGFloat
    var open: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(NowayPreferences.Key.haptics) private var hapticsEnabled = true
    @State private var isWorking = false
    /// The outcome of the last swipe, so a refused request still buzzes.
    @State private var lastOutcome: Bool?
    /// Distance the card is pulled to the right, revealed during the drag.
    @State private var offset: CGFloat = 0
    /// How far a full swipe must travel to run the action on release.
    private let fullSwipeDistance: CGFloat = 150

    var body: some View {
        ZStack(alignment: .leading) {
            swipeBackground
            card
                .offset(x: offset)
                .gesture(swipeGesture)
        }
        .clipShape(.rect(cornerRadius: 18))
        // The sheet is a plain ScrollView, not a List, so the native
        // `swipeActions` modifier is ignored here: the card owns its drag.
        // Left to right is the only direction it accepts, so vertical
        // scrolling keeps working.
        .accessibilityAction(named: NowayLocalized(swipeTitle)) { perform() }
            .sensoryFeedback(.success, trigger: lastOutcome) { _, outcome in
                hapticsEnabled && outcome == true
            }
            .sensoryFeedback(.error, trigger: lastOutcome) { _, outcome in
                hapticsEnabled && outcome == false
            }
    }

    /// The action revealed under the card while it is pulled right.
    private var swipeBackground: some View {
        HStack(spacing: 8) {
            Image(systemName: swipeIcon)
                .font(.subheadline.weight(.semibold))
            NowayText(swipeTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background((job.isActive ? Color.orange : Color.red).opacity(0.85))
        .opacity(min(1, Double(offset) / 60))
        .accessibilityHidden(true)
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                // Only a clearly horizontal pull moves the card; a vertical
                // drag is left to the sheet's scroll view.
                guard abs(value.translation.width) > abs(value.translation.height),
                      !isWorking else { return }
                offset = min(fullSwipeDistance + 30, max(0, value.translation.width))
            }
            .onEnded { value in
                guard offset > 0 else { return }
                let travelled = min(fullSwipeDistance + 30, max(0, value.translation.width))
                let commits = travelled >= fullSwipeDistance && !isWorking
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { offset = 0 }
                if commits { perform() }
            }
    }

    private var card: some View {
        Group {
            if job.isReady {
                Button(action: open) { content }
                    .buttonStyle(.plain)
                    .accessibilityHint(NowayLocalized("Opens the prepared clip"))
                    .accessibilityIdentifier("noway.processing.open")
            } else {
                content
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .leading)
        .background(background, in: .rect(cornerRadius: 18))
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .overlay { attentionOutline }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("noway.processing.job")
    }

    @ViewBuilder
    private var attentionOutline: some View {
        // A failure is a state of the whole card, not only of its text:
        // the outline turns red so it reads at a glance in the stack.
        if job.needsAttention {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.red.opacity(0.7), lineWidth: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var swipeTitle: String {
        job.isActive ? "Cancel" : "Delete"
    }

    private var swipeIcon: String {
        job.isActive ? "xmark.circle" : "trash"
    }

    /// One swipe, one request: the card stays busy until the store answers.
    private func perform() {
        guard !isWorking else { return }
        isWorking = true
        lastOutcome = nil
        Task { @MainActor in
            defer { isWorking = false }
            if job.isActive {
                await store.cancel(jobID: job.id)
                // A connection loss leaves the job active-looking, so it is
                // reported as a failure rather than a stopped run.
                let status = store.jobs.first(where: { $0.id == job.id })?.status
                lastOutcome = status == "cancelled" || status == "downloadFailed"
            } else {
                lastOutcome = await store.remove(jobID: job.id)
            }
        }
    }

    private var background: Color {
        job.needsAttention
            ? Color.red.opacity(0.12)
            : Color(uiColor: .secondarySystemGroupedBackground)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                preview
                    .frame(width: 34, height: 44)
                    .clipShape(.rect(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(NowayLocalized(statusTitle))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(job.needsAttention ? Color.red : Color.primary)
                        .lineLimit(2)
                    if let subtitle = errorSubtitle {
                        Text(NowayLocalized(subtitle))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let fraction = job.presentation.fraction {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                }
                Spacer(minLength: 0)
                if job.presentation.isWaiting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.gray)
                        .accessibilityLabel(NowayLocalized(job.presentation.label))
                        .accessibilityIdentifier("noway.processing.stage.loader")
                } else if job.needsAttention {
                    Button {
                        Task { await store.retry(jobID: job.id) }
                    } label: {
                        Text(NowayLocalized("Retry"))
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("noway.processing.retry")
                } else if job.isReady {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
            }
            if let fraction = job.presentation.fraction {
                ProgressView(value: fraction)
                    .tint(job.isReady ? .green : .gray)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: fraction)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusTitle: String {
        switch job.status {
        case "connectionLost": "Connection lost"
        case "downloadFailed": "Download failed"
        case "failed": "Processing failed"
        default: job.presentation.label
        }
    }

    private var errorSubtitle: String? {
        switch job.status {
        case "connectionLost": "Check connection and retry."
        case "downloadFailed", "failed", "cancelled": "Tap retry to try again."
        default: job.error
        }
    }

    @ViewBuilder
    private var preview: some View {
        NowayJobPoster(source: store.sourceURL(for: job.id))
            .accessibilityIdentifier("noway.processing.poster")
    }
}

/// Decodes only the saved, local clip (never an unauthenticated remote URL).
/// Keyed task prevents a recycled row from displaying a different job's frame.
private struct NowayJobPoster: View {
    let source: URL?
    @State private var displayed: URL?
    @State private var image: UIImage?
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Rectangle().fill(.white.opacity(0.09))
                if let source, displayed == source, let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                } else {
                    Image(systemName: "film.stack").foregroundStyle(.secondary)
                }
            }
        }
        .task(id: source) {
            displayed = nil; image = nil
            guard let source, let frame = await NowayCapturePoster.frame(from: source),
                  !Task.isCancelled else { return }
            image = UIImage(cgImage: frame); displayed = source
        }
    }
}

#if DEBUG
@MainActor
private struct NowayProcessingStatesPreview: PreviewProvider {
    static var previews: some View {
        NowayProcessingSheet(store: .stagePreview).previewDisplayName("Working · local fixture")
    }
}
#endif

#endif
