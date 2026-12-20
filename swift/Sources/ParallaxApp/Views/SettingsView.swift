#if os(iOS)
import SwiftUI
import ParallaxKit

/// The original app's sliders, plus the settings the rebuild adds.
struct SettingsView: View {
    /// Called when the screen is shown inline instead of as a presentation.
    var onClose: (() -> Void)?

    @EnvironmentObject private var model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingLifecycleLog = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Parallax") {
                    VStack(alignment: .leading) {
                        Text("Amount")
                        Slider(value: $model.settings.parallaxScale, in: 0...2)
                        Text(amountCaption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading) {
                        Text("Content distance")
                        Slider(value: $model.settings.planeDistance, in: 0.1...2)
                        Text(String(format: "%.2f m behind the screen", model.settings.planeDistance))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Renderer") {
                    Picker("Path", selection: $model.settings.renderPath) {
                        Text("Projected plane").tag(RenderPath.projectedPlane)
                        Text("Fragment warp").tag(RenderPath.fragmentWarp)
                        Text("Depth raymarch").tag(RenderPath.rayMarch)
                    }
                    if model.settings.renderPath == .rayMarch {
                        Stepper(
                            "Ray steps: \(model.settings.raymarchSteps)",
                            value: $model.settings.raymarchSteps,
                            in: 8...96,
                            step: 8
                        )
                    }
                    Picker("Debug view", selection: $model.settings.debugMode) {
                        Text("Off").tag(DebugMode.off)
                        Text("Depth").tag(DebugMode.depth)
                        Text("Full screen").tag(DebugMode.fullScreen)
                    }
                }

                Section("Screen") {
                    VStack(alignment: .leading) {
                        Text("Size calibration")
                        Slider(value: $model.settings.calibrationMultiplier, in: 0.5...1.5)
                        Text(calibrationCaption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Tracking") {
                    LabeledContent("State", value: model.isTracking ? "Tracked" : "Searching")
                    LabeledContent("Poses buffered", value: "\(model.poseCount)")
                    if let ipd = model.eyeDistance {
                        LabeledContent("Interpupillary", value: String(format: "%.1f mm", ipd * 1000))
                    }
                    if let device = model.deviceIdentifier {
                        LabeledContent("Device", value: device)
                    }
                    Button("Re-centre the window") { model.resetCentre() }
                        .buttonStyle(.glass)
                }

                Section("Debug") {
                    Button {
                        showingLifecycleLog = true
                    } label: {
                        Label("Lifecycle log", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.glass)
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if let onClose { onClose() } else { dismiss() }
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Close")
                }
            }
            .sheet(isPresented: $showingLifecycleLog) {
                LifecycleLogView()
                    .presentationBackground(.thinMaterial)
                    .preferredColorScheme(.dark)
            }
        }
    }

    private var amountCaption: String {
        let value = model.settings.parallaxScale
        if value <= 0.01 { return "Flat: the screen stops behaving as a window." }
        if value < 0.8 { return "Softer than authored." }
        if value <= 1.2 { return "As authored." }
        return "Stronger than authored, and likelier to cause discomfort."
    }

    private var calibrationCaption: String {
        let origin = ScreenMetrics.forMachineIdentifier(
            model.deviceIdentifier,
            calibrationMultiplier: model.settings.calibrationMultiplier
        ).origin
        switch origin {
        case .knownDevice:
            return "Panel size taken from the device table."
        case .calibrated:
            return "Table size scaled by \(String(format: "%.2f", model.settings.calibrationMultiplier))."
        case .estimate:
            return "This device is not in the table, so the size is estimated. Tune it against a known object."
        }
    }
}

/// One lifecycle event with the moment it happened.
struct LifecycleLogEntry: Identifiable {
    let id = UUID()
    let date: Date
    let source: Source
    let name: String

    enum Source: String {
        case app = "App"
        case view = "View"

        var systemImage: String {
            switch self {
            case .app: "iphone"
            case .view: "rectangle.on.rectangle"
            }
        }
    }
}

/// Lab 3: logs the app's scene phase and this view's own lifecycle.
///
/// Events are appended newest-first to the list and also printed to the
/// console with `print`, so the same trace is readable in Xcode.
struct LifecycleLogView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [LifecycleLogEntry] = []

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    ContentUnavailableView(
                        "No events yet",
                        systemImage: "clock",
                        description: Text("Lifecycle events appear here as they happen.")
                    )
                } else {
                    List(entries) { entry in
                        row(entry)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Lifecycle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        entries.removeAll()
                        log(.view, "cleared")
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .disabled(entries.isEmpty)
                    .accessibilityLabel("Clear log")
                }
            }
        }
        .onAppear {
            log(.view, "onAppear")
            log(.app, "scenePhase → \(scenePhase.label)")
        }
        .onDisappear {
            // onDisappear runs while the view is going away, so no UI update is
            // needed; the console trace still records it.
            print("[lifecycle] View onDisappear")
        }
        .onChange(of: scenePhase) { _, phase in
            log(.app, "scenePhase → \(phase.label)")
        }
    }

    private func row(_ entry: LifecycleLogEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.source.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.subheadline)
                Text(entry.source.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text(entry.date, format: .dateTime.hour().minute().second())
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func log(_ source: LifecycleLogEntry.Source, _ name: String) {
        print("[lifecycle] \(source.rawValue) \(name)")
        entries.insert(
            LifecycleLogEntry(date: .now, source: source, name: name),
            at: 0
        )
    }
}

private extension ScenePhase {
    var label: String {
        switch self {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }
}
#endif
