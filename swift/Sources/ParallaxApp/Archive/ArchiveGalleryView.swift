#if os(iOS)
import SwiftUI
import ParallaxKit

/// The private archive, local-first: a gallery of kept views with an empty state
/// and navigation into the existing parallax scene player.
struct ArchiveGalleryView: View {
    @State private var entries: [ArchiveEntry] = []

    private var index: ArchiveIndex { ArchiveIndex(entries: entries) }

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    emptyState
                } else {
                    gallery
                }
            }
            .navigationTitle("Archive")
            .navigationDestination(for: ArchiveEntry.self) { entry in
                ArchiveSceneView(entry: entry)
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No memories yet", systemImage: "photo.stack")
        } description: {
            Text("Views you keep stay on this device. Nothing is uploaded.")
        } actions: {
            Button("Load sample archive") {
                entries = SampleCatalog.syntheticEntries()
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
        }
    }

    private var gallery: some View {
        let onThisDay = index.onThisDay(reference: .now)
        return List {
            if !onThisDay.isEmpty {
                Section {
                    ForEach(onThisDay) { entry in
                        row(for: entry)
                    }
                } header: {
                    Label("On This Day", systemImage: "clock.arrow.circlepath")
                }
            }

            ForEach(index.monthSections()) { section in
                Section {
                    ForEach(section.entries) { entry in
                        row(for: entry)
                    }
                } header: {
                    Text(section.month.formatted(.dateTime.month(.wide).year()))
                }
            }
        }
        .listStyle(.plain)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Clear") { entries = [] }
            }
        }
    }

    private func row(for entry: ArchiveEntry) -> some View {
        NavigationLink(value: entry) {
            HStack(spacing: 14) {
                cover(for: entry)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(.headline)
                    Text(entry.capturedAt.formatted(.dateTime.day().month(.abbreviated).year()))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(entry.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, 2)
        }
        .accessibilityLabel("\(entry.title). \(entry.summary)")
    }

    @ViewBuilder
    private func cover(for entry: ArchiveEntry) -> some View {
        switch entry.cover {
        case .symbol(let name):
            ZStack {
                LinearGradient(
                    colors: [.teal.opacity(0.55), .indigo.opacity(0.75)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: name)
                    .font(.title2)
                    .foregroundStyle(.white)
            }
        case .asset(let name):
            Image(name)
                .resizable()
                .scaledToFill()
        }
    }
}

/// Opens one archived memory in the existing parallax renderer.
///
/// The sample clip is bundled, so this is the real playback path, not a mock. If
/// the clip is missing the screen says so instead of pretending.
struct ArchiveSceneView: View {
    let entry: ArchiveEntry

    var body: some View {
        Group {
            if let url = entry.clip.localURL() {
                ParallaxSceneView(clip: ClipItem(url: url))
            } else {
                ContentUnavailableView(
                    "Clip not available",
                    systemImage: "film",
                    description: Text("This entry points at a clip that is not on the device.")
                )
            }
        }
    }
}
#endif
