import SwiftUI
import UIKit
import WidgetKit
import ParallaxKit

struct MemoryWidgetView: View {
    let entry: MemoryEntry

    private var sample: MemorySample { entry.sample }

    private var dateText: String? {
        entry.capturedAt?.label()
    }

    var body: some View {
        Group {
            if sample.bundledCoverURL != nil {
                populatedMemory
            } else {
                emptyState
            }
        }
        .widgetURL(sample.bundledCoverURL != nil ? memoryURL : cameraURL)
    }

    /// The recorder, for the empty state: a tap anywhere on the tile.
    private var cameraURL: URL? { URL(string: "noway://camera") }

    /// Shown until the extension ships a cover: the way sign, then an
    /// invitation to record the first memory. The whole tile opens the
    /// recorder through `noway://camera`.
    private var emptyState: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            NowayWaymark()
                .frame(width: 40, height: 40)

            Text("Noway")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.top, 6)

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 11, weight: .bold))
                Text("Open camera")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .foregroundStyle(.white)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: -6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Noway")
        .accessibilityHint("Opens the camera to shoot your first scene")
        .containerBackground(for: .widget) { Color.black }
    }

    private var populatedMemory: some View {
        ZStack {
            MemoryCover(sample: sample)
                .overlay {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.15), .black.opacity(0.55)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }

            VStack(alignment: .leading, spacing: 0) {
                place
                    .frame(maxWidth: .infinity, alignment: .center)

                Spacer(minLength: 6)

                if let dateText {
                    dateLabel(dateText)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .padding(10)
        }
        .containerBackground(for: .widget) {
            Color.black
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens this memory")
    }

    /// The memory on screen, not the camera. The bundled sample number is the
    /// only identity the extension knows, so the app resolves it back to the
    /// matching clip when the widget is tapped.
    private var memoryURL: URL? {
        var components = URLComponents()
        components.scheme = "noway"
        components.host = "memory"
        components.queryItems = [URLQueryItem(name: "key", value: sample.imageName)]
        return components.url
    }

    /// Where the cover was taken. The samples are the only content the
    /// extension ships, so the place comes from the same bundled sample as
    /// the image instead of a made-up city.
    private var place: some View {
        Label(sample.place, systemImage: "mappin.and.ellipse")
            .font(.system(size: 15, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
    }

    private func dateLabel(_ dateText: String) -> some View {
        Text(dateText)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
    }

    private var accessibilityText: String {
        [sample.place, dateText].compactMap { $0 }.joined(separator: ". ")
    }
}

/// The Noway way sign, shipped with the extension so the widget keeps the
/// same artwork as the app header without depending on the app bundle.
private struct NowayWaymark: View {
    var body: some View {
        Group {
            if let image = waymarkImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "photo.stack")
                    .font(.title2)
                    .foregroundStyle(.white)
            }
        }
    }

    private var waymarkImage: UIImage? {
        guard let url = Bundle.main.url(forResource: "waymark-light", withExtension: "png") else {
            return UIImage(named: "waymark-light")
        }
        return UIImage(contentsOfFile: url.path)
    }
}

/// The first frame of the sample clip, shipped with the extension.
private struct MemoryCover: View {
    let sample: MemorySample
    var body: some View {
        GeometryReader { proxy in
            if let image = coverImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
            } else {
                LinearGradient(
                    colors: [Color(white: 0.32), Color(white: 0.16), .black],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }

    private var coverImage: UIImage? {
        guard let url = sample.bundledCoverURL else { return nil }
        return UIImage(contentsOfFile: url.path)
    }
}

/// One bundled cover and the place it actually shows.
///
/// The place is verified from the image itself, so the widget never names a
/// city the picture does not show. Shared by the cover and the caption so both
/// always agree for a given day.
struct MemorySample: Sendable {
    let imageName: String
    let place: String

    var bundledCoverURL: URL? {
        Bundle.main.url(forResource: imageName, withExtension: "jpg", subdirectory: "MemoryCovers")
    }

    static let all: [MemorySample] = [
        MemorySample(imageName: "1", place: "Garden"),
        MemorySample(imageName: "2", place: "Paris"),
        MemorySample(imageName: "3", place: "Deer Park"),
        MemorySample(imageName: "5", place: "Amsterdam"),
    ]

    /// The sample shown at an instant. The step is derived from absolute
    /// time, so every widget and every timeline reload agree on which memory
    /// is current instead of restarting from the first one.
    static func rotating(at date: Date, interval: TimeInterval = 10) -> MemorySample {
        let step = Int((date.timeIntervalSince1970 / interval).rounded(.down))
        return all[((step % all.count) + all.count) % all.count]
    }
}
