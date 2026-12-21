#if os(iOS)
import SwiftUI

/// Developer-only settings, reached by triple-tapping the Noway title on the
/// Settings screen. Everything here can break uploads or expose internals, so
/// it stays out of the regular, user-facing settings.
struct DeveloperSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(NowayPreferences.Key.parallaxStrength) private var parallaxStrength = 1.0
    @AppStorage(NowayPreferences.Key.apiBaseURL) private var apiBaseURLOverride = ""
    @AppStorage(NowayPreferences.Key.memoryNudges) private var memoryNudgesEnabled = false
    @AppStorage(NowayPreferences.Key.loadMockVideos) private var loadMockVideos = false
    @AppStorage(NowayPreferences.Key.mockMP4Capture) private var mockMP4Capture = false
    @State private var serviceURL = ""
    @State private var urlError: String?
    @State private var probe = NowayServiceHealthProbe()
    @State private var nudge = NowayMemoryNudge.shared
    #if DEBUG
    @State private var showingDiagnostics = false
    #endif

    /// The URL currently typed in the field, or nil while it is invalid.
    private var editedBaseURL: URL? {
        NowayPreferences.normalizedURL(serviceURL)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    librarySection
                    arSection
                    notificationsSection
                    serviceSection
                    onboardingSection
                    #if DEBUG
                    diagnosticsSection
                    #endif
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .scrollIndicators(.hidden)
            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
            .navigationTitle(NowayLocalized("Developer settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NowayLocalized("Done")) { dismiss() }
                }
            }
        }
        .tint(.gray)
        .onAppear {
            serviceURL = apiBaseURLOverride.isEmpty ? NowayPreferences.defaultBaseURL.absoluteString : apiBaseURLOverride
            Task { await nudge.refreshAuthorization() }
        }
        .onChange(of: memoryNudgesEnabled) { _, enabled in
            if enabled {
                Task { await nudge.requestAuthorizationIfNeeded() }
            } else {
                nudge.cancelScheduledReminder()
            }
        }
        .onChange(of: serviceURL) { _, _ in
            probe.reset()
            urlError = nil
        }
        #if DEBUG
        .sheet(isPresented: $showingDiagnostics) {
            LifecycleLogView()
                .presentationBackground(.thinMaterial)
                .preferredColorScheme(.dark)
        }
        #endif
    }

    private var arSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("AR playback"))
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(NowayLocalized("Parallax strength"), systemImage: "arrow.left.and.right")
                        Spacer()
                        Text(parallaxStrength, format: .number.precision(.fractionLength(2)))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $parallaxStrength, in: NowayPreferences.parallaxStrengthRange)
                        .tint(.gray)
                        .accessibilityLabel(NowayLocalized("Parallax strength"))
                        .accessibilityValue(Text(parallaxStrength, format: .number.precision(.fractionLength(2))))
                        .accessibilityIdentifier("settings.parallaxStrength")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    /// Loads the bundled sample clips into the gallery, for checking the UI
    /// without a server or a real capture.
    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Library"))
            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: $loadMockVideos) {
                    Label(NowayLocalized("Load mock videos"), systemImage: "film.stack")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .accessibilityIdentifier("settings.loadMockVideos")
                NowayText("Adds the bundled sample clips to the gallery. They are demos, not your videos.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                Divider()
                Toggle(isOn: $mockMP4Capture) {
                    Label(NowayLocalized("Mock MP4 capture"), systemImage: "film")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .accessibilityIdentifier("settings.mockMP4Capture")
                NowayText("Uploads new clips as an ordinary MP4 through the mock passthrough pipeline when signed in. The server must support mp4-v1; otherwise the upload is refused. It is not a spatial result.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private var onboardingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Onboarding"))
            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: Binding(
                    get: { NowayOnboardingStore.shared.isDisabled },
                    set: { NowayOnboardingStore.shared.setDisabled($0) }
                )) {
                    Label(NowayLocalized("Disable onboarding"), systemImage: "view.3d")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .accessibilityIdentifier("settings.disableOnboarding")
                NowayText("Skips the guided walkthrough for testing. Turn it off to continue or replay onboarding.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                Divider()
                Button {
                    NowayOnboardingStore.shared.setDisabled(false)
                    NowayOnboardingStore.shared.restart()
                    dismiss()
                } label: {
                    rowLabel(NowayLocalized("Replay onboarding"), value: nil, systemImage: "arrow.counterclockwise")
                }
                .accessibilityIdentifier("settings.replayOnboarding")
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private var serviceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Processing service"))
            VStack(alignment: .leading, spacing: 12) {
                TextField("http://host:8000", text: $serviceURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.callout.monospaced())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .accessibilityLabel(NowayLocalized("Service URL"))
                    .accessibilityIdentifier("settings.serviceURL")

                if let urlError {
                    Text(urlError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                } else if editedBaseURL == nil && !serviceURL.isEmpty {
                    NowayText("Enter a full http or https URL to check the service.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }

                ViewThatFits(in: .horizontal) {
                    serviceButtons(spacing: 10)
                    serviceButtons(spacing: 8, stacked: true)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 4)

                healthRow
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
            NowayText("Uploads are processed in mock mode; finished scenes are sample output, not your clip.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
        }
    }

    private var notificationsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Notifications"))
            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: $memoryNudgesEnabled) {
                    Label(NowayLocalized("Memory nudges"), systemImage: "bell")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .accessibilityIdentifier("settings.memoryNudges")
                HStack {
                    Label(NowayLocalized("Permission"), systemImage: "checkmark.shield")
                    Spacer()
                    Text(nudge.authorizationLabel)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(NowayLocalized("Permission"))
                .accessibilityValue(nudge.authorizationLabel)
                if nudge.authorization == .denied {
                    Divider()
                    Button {
                        NowayPreferences.openSystemSettings()
                    } label: {
                        rowLabel(NowayLocalized("Open Settings"), value: nil, systemImage: "gear")
                    }
                    .accessibilityIdentifier("settings.openNotificationSettings")
                } else if nudge.authorization == .notAsked {
                    Divider()
                    Button {
                        Task { await nudge.requestAuthorizationIfNeeded(explicit: true) }
                    } label: {
                        rowLabel(NowayLocalized("Request access"), value: nil, systemImage: "bell")
                    }
                    .accessibilityIdentifier("settings.requestNotifications")
                }
                NowayText("After you leave the app, a nudge opens the memory it names.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    @ViewBuilder
    private func serviceButtons(spacing: CGFloat, stacked: Bool = false) -> some View {
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            : AnyLayout(HStackLayout(spacing: spacing))
        layout {
            Button(NowayLocalized("Save")) { saveServiceURL() }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .disabled(editedBaseURL == nil)
                .accessibilityIdentifier("settings.saveService")
            Button(NowayLocalized("Reset")) {
                NowayPreferences.resetBaseURL()
                serviceURL = NowayPreferences.defaultBaseURL.absoluteString
                urlError = nil
                probe.reset()
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier("settings.resetService")
            Button {
                guard let url = editedBaseURL else { return }
                Task { await probe.check(baseURL: url) }
            } label: {
                Label(NowayLocalized("Check"), systemImage: "antenna.radiowaves.left.and.right")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .disabled(probe.state == .checking || editedBaseURL == nil)
            .accessibilityIdentifier("settings.checkService")
        }
    }

    @ViewBuilder
    private var healthRow: some View {
        switch probe.state {
        case .idle:
            Label(NowayLocalized("Not checked"), systemImage: "circle.dashed")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .checking:
            Label(NowayLocalized("Checking…"), systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .online(let mode):
            Label { NowayText("Online · %@ mode", mode) } icon: { Image(systemName: "checkmark.circle") }
                .font(.caption)
                .foregroundStyle(.green)
        case .offline(let message):
            Label { NowayText("Offline · %@", message) } icon: { Image(systemName: "exclamationmark.triangle") }
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    #if DEBUG
    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Diagnostics"))
            Button {
                showingDiagnostics = true
            } label: {
                rowLabel(NowayLocalized("Lifecycle log"), value: nil, systemImage: "clock.arrow.circlepath")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier("settings.diagnostics")
        }
    }
    #endif

    private func saveServiceURL() {
        guard let url = NowayPreferences.normalizedURL(serviceURL) else {
            urlError = NowayLocalized("Enter a full http or https URL, for example http://192.168.1.89:8000.")
            return
        }
        NowayPreferences.saveBaseURL(url.absoluteString)
        apiBaseURLOverride = url.absoluteString
        serviceURL = url.absoluteString
        urlError = nil
        probe.reset()
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 6)
    }

    private func rowLabel(_ title: String, value: String?, systemImage: String) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            if let value {
                Text(value).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(.rect)
    }
}
#endif
