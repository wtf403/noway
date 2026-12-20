#if os(iOS)
import SwiftUI
import UIKit

/// One tracking readout, shared by the feed and the scene player.
struct CameraDebugSnapshot: Equatable {
    var selectedEye: CGPoint?
    var otherEye: CGPoint?
    /// Midpoint between the two pupils, where the gaze beam starts.
    var eyeCentre: CGPoint?
    var gazeTarget: CGPoint?
    var gazeInsideScreen = false
    var screenDistance: Float?
    var interpupillaryDistance: Float?
    var isTracked = false
}

/// A full-screen look at the front camera while tracking.
///
/// The preview fills the display so the face and the projected pupils share one
/// coordinate space. The readout sits in a glass card at the bottom, and the back
/// control returns to the feed. The gaze "lasers" are drawn separately, above this
/// view, so they never intercept touches.
struct CameraDebugView: View {
    let cameraImage: UIImage?
    let snapshot: CameraDebugSnapshot
    let onRecentre: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack {
            cameraPreview
            controls
        }
        .accessibilityElement(children: .contain)
    }

    /// The preview fills the display, so the face and the projected pupils share one
    /// coordinate space with the lasers drawn over this view. The safe area is ignored
    /// here alone, which keeps the controls clear of the notch and the home indicator.
    private var cameraPreview: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black

                if let cameraImage {
                    Image(uiImage: cameraImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "camera.metering.unknown")
                            .font(.largeTitle)
                        Text("Waiting for the front camera")
                            .font(.headline)
                        Text("Allow camera access and keep your face in view.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                }
            }
        }
        .ignoresSafeArea()
    }

    /// A back arrow at the top and the readout at the bottom, both inside the safe
    /// area.
    private var controls: some View {
        VStack(spacing: 12) {
            HStack {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Back to videos")
                Spacer()
            }

            Spacer(minLength: 0)

            readoutCard
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var readoutCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Camera debug", systemImage: "camera.viewfinder")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Button {
                    onRecentre()
                } label: {
                    Label("Recentre", systemImage: "scope")
                        .labelStyle(.titleOnly)
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .accessibilityLabel("Recentre the window")
            }
            readout
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .shadow(color: .black.opacity(0.3), radius: 20, y: 8)
    }

    private var readout: some View {
        VStack(alignment: .leading, spacing: 4) {
            statistic("IPD", snapshot.interpupillaryDistance.map { String(format: "%.1f mm", $0 * 1000) } ?? "—")
            statistic("Distance", snapshot.screenDistance.map { String(format: "%.0f cm", $0 * 100) } ?? "—")
            statistic("Gaze", gazeLabel)
        }
        .font(.caption.monospacedDigit())
    }

    private func statistic(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
        }
    }

    private var gazeLabel: String {
        guard snapshot.isTracked else { return "Searching" }
        return snapshot.gazeInsideScreen ? "On screen" : "Beyond screen"
    }
}

/// Hair-line "lasers" from the tracked pupil: faint rays to the four screen
/// corners, and a bright beam to the point the gaze lands on. Thin strokes only,
/// so the window underneath stays readable.
struct CameraDebugLasers: View {
    let snapshot: CameraDebugSnapshot
    /// Set when the lasers are drawn over the mirrored selfie preview, so the beam
    /// starts on the face the viewer sees rather than on the un-mirrored sensor image.
    var mirrored = false

    private let laser = Color(red: 0.98, green: 0.24, blue: 0.85)

    var body: some View {
        Canvas { context, size in
            guard snapshot.isTracked, let centre = snapshot.eyeCentre else { return }
            let origin = point(centre, in: size)

            var rays = Path()
            for corner in [CGPoint(x: 0, y: 0), CGPoint(x: size.width, y: 0),
                           CGPoint(x: 0, y: size.height), CGPoint(x: size.width, y: size.height)] {
                rays.move(to: origin)
                rays.addLine(to: corner)
            }
            context.stroke(rays, with: .color(laser.opacity(0.5)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

            if let other = snapshot.otherEye {
                context.fill(dot(at: point(other, in: size), radius: 3.5),
                             with: .color(.white.opacity(0.5)))
            }

            if let target = snapshot.gazeTarget {
                let hit = point(target, in: size)
                var beam = Path()
                beam.move(to: origin)
                beam.addLine(to: hit)
                context.stroke(beam, with: .color(laser.opacity(snapshot.gazeInsideScreen ? 0.95 : 0.4)),
                               style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                context.stroke(dot(at: hit, radius: 8),
                               with: .color(laser.opacity(snapshot.gazeInsideScreen ? 1 : 0.4)),
                               lineWidth: 2)
            }

            context.fill(dot(at: origin, radius: 5), with: .color(.red))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func point(_ value: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: (mirrored ? 1 - value.x : value.x) * size.width,
                y: value.y * size.height)
    }

    private func dot(at point: CGPoint, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius,
                               width: radius * 2, height: radius * 2))
    }
}

/// A crosshair marking where the gaze currently lands on the screen. Toggled
/// separately from the camera readout.
struct CameraLookPoint: View {
    let snapshot: CameraDebugSnapshot

    var body: some View {
        GeometryReader { proxy in
            if snapshot.isTracked, let target = snapshot.gazeTarget {
                let point = CGPoint(x: target.x * proxy.size.width,
                                    y: target.y * proxy.size.height)
                ZStack {
                    Circle()
                        .stroke(.green.opacity(snapshot.gazeInsideScreen ? 1 : 0.4), lineWidth: 2)
                        .frame(width: 28, height: 28)
                    Circle()
                        .fill(.green)
                        .frame(width: 6, height: 6)
                    Rectangle()
                        .fill(.green.opacity(0.9))
                        .frame(width: 1.5, height: 40)
                    Rectangle()
                        .fill(.green.opacity(0.9))
                        .frame(width: 40, height: 1.5)
                }
                .position(point)
                .shadow(color: .black.opacity(0.6), radius: 3)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
