#if os(iOS)
import SwiftUI
import AVFoundation
import CoreLocation

/// Shared by Home and Preferences so cached credentials never look like a
/// freshly verified session. This does not grant access or replace sign-in.
struct NowayPrivateLibraryNotice: View {
    private var account: NowayAppleAccount { .shared }

    @ViewBuilder var body: some View {
        switch account.privateLibraryState {
        case .checking:
            Label(NowayLocalized("Checking your account…"), systemImage: "lock")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .reconnect:
            VStack(spacing: 8) {
                Label(NowayLocalized("Reconnect to open your private videos."), systemImage: "lock")
                    .font(.footnote)
                Button(NowayLocalized("Retry connection")) { Task { await account.refresh() } }
                    .buttonStyle(.glass)
            }
        case .signInAgain:
            Label(NowayLocalized("Sign out and sign in again to open your private videos."), systemImage: "lock.trianglebadge.exclamationmark")
                .font(.footnote)
        case .signedOut, .ready:
            EmptyView()
        }
    }
}

/// Full-screen Preferences, opened from the gallery's header button.
///
/// Preferences are stored with `@AppStorage` and read by the rest of the app.
/// Developer-only settings are hidden behind a triple tap on the "Preferences" title.
struct AccountView: View {
    /// Called when the screen is shown inline instead of as a presentation.
    var onClose: (() -> Void)?
    var onSignOut: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(NowayPreferences.Key.haptics) private var hapticsEnabled = true
    @AppStorage(NowayPreferences.Key.appearance) private var appearanceRaw = NowayPreferences.Appearance.system.rawValue
    @AppStorage(NowayPreferences.Key.language) private var languageRaw = NowayLanguage.system.rawValue
    @AppStorage(NowayPreferences.Key.headTracking) private var headTrackingByDefault = false
    @State private var pendingHeadTrackingOptIn: UUID?
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var userLocation = NowayUserLocation()
    @State private var locationStatus = CLLocationManager().authorizationStatus
    @State private var showingDeveloperSettings = false

    @State private var confirmDelete = false
    @State private var accountBusy = false
    @State private var accountError = false

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ScrollView {
                    settingsContent
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .frame(minHeight: proxy.size.height, alignment: .top)
                }
                .scrollIndicators(.hidden)
            }
            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
            .navigationTitle(NowayLocalized("Preferences"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(NowayLocalized("Preferences"))
                        .font(.headline)
                        .contentShape(.rect)
                        .onTapGesture(count: 3) { showingDeveloperSettings = true }
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityHint(NowayLocalized("Triple-tap to open developer settings"))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        if let onClose { onClose() } else { dismiss() }
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(NowayLocalized("Close"))
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .tint(.gray)
        .preferredColorScheme(resolvedScheme)
        .onAppear {
            refreshCameraStatus()
            locationStatus = userLocation.authorizationStatus
        }
        .onDisappear { pendingHeadTrackingOptIn = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                refreshCameraStatus()
                locationStatus = userLocation.authorizationStatus
            }
        }
        .onChange(of: userLocation.authorizationStatus) { _, status in
            locationStatus = status
        }
        .sheet(isPresented: $showingDeveloperSettings) {
            DeveloperSettingsView()
                .presentationBackground(.thinMaterial)
                .preferredColorScheme(.dark)
        }
    }

    private var settingsContent: some View {
        VStack(spacing: 18) {
            languageSection
            permissionsSection
            NowayRemotePushSettings()
            captureSection
            playbackSection
            // Resizable gap: grows to push sign out to the bottom on tall
            // screens, shrinks to its minimum when the settings overflow and
            // the view scrolls.
            Spacer(minLength: 32)
                .frame(maxWidth: .infinity)
            sessionSection
        }
    }

    private var playbackSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Playback"))
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(
                    get: { headTrackingByDefault || pendingHeadTrackingOptIn != nil },
                    set: { enabled in setHeadTrackingDefault(enabled) }
                )) {
                    Label(NowayLocalized("Head-tracked parallax"), systemImage: "camera")
                }
                .accessibilityIdentifier("settings.headTracking")
                .accessibilityHint(NowayLocalized("Sets the default for new feed sessions."))
                NowayText("When you open the feed, use the front camera to shift the view as you move your head.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if cameraStatus == .denied || cameraStatus == .restricted {
                    NowayText("Camera access is off. Head-tracked parallax needs camera access.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    /// Only an explicit switch-on may prompt. Preferences never starts an AR
    /// or camera capture session. A cancelled or departed request cannot save.
    private func setHeadTrackingDefault(_ enabled: Bool) {
        pendingHeadTrackingOptIn = nil
        guard enabled else {
            headTrackingByDefault = false
            return
        }
        refreshCameraStatus()
        switch cameraStatus {
        case .authorized:
            headTrackingByDefault = true
        case .notDetermined:
            let id = UUID()
            pendingHeadTrackingOptIn = id
            Task { @MainActor in
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                guard pendingHeadTrackingOptIn == id else { return }
                pendingHeadTrackingOptIn = nil
                refreshCameraStatus()
                headTrackingByDefault = granted && cameraStatus == .authorized
            }
        default:
            headTrackingByDefault = false
        }
    }

    private func refreshCameraStatus() {
        cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if cameraStatus != .authorized, headTrackingByDefault {
            headTrackingByDefault = false
        }
    }

    private var captureSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Capture"))
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(NowayLocalized("Appearance"), systemImage: "circle.lefthalf.filled")
                    Picker(selection: $appearanceRaw) {
                        ForEach(NowayPreferences.Appearance.displayOrder) { appearance in
                            Text(appearance.title).tag(appearance.rawValue)
                        }
                    } label: {
                        Text(NowayLocalized("Appearance"))
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .tint(.gray)
                    .accessibilityIdentifier("settings.appearance")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()
                Toggle(isOn: $hapticsEnabled) {
                    Label(NowayLocalized("Haptics"), systemImage: "waveform")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private var resolvedScheme: ColorScheme? {
        switch NowayPreferences.Appearance(rawValue: appearanceRaw) ?? .system {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Language"))
            VStack(spacing: 0) {
                HStack {
                    Label(NowayLocalized("Language"), systemImage: "globe")
                    Spacer(minLength: 12)
                    Picker(selection: languageSelection) {
                        ForEach(NowayLanguage.available) { language in
                            Text(language.nativeName).tag(language.rawValue)
                        }
                    } label: {
                        Text(effectiveLanguage.nativeName)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .tint(.gray)
                    .accessibilityIdentifier("settings.language")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private var languageSelection: Binding<String> {
        Binding(
            get: { effectiveLanguage.rawValue },
            set: { languageRaw = $0 }
        )
    }

    private var effectiveLanguage: NowayLanguage {
        let choice = NowayLanguage(rawValue: languageRaw) ?? .system
        return choice == .system ? NowayLanguage.current : choice
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(NowayLocalized("Permissions"))
            VStack(spacing: 0) {
                HStack {
                    Label(NowayLocalized("Camera"), systemImage: "camera")
                    Spacer()
                    Text(cameraLabel)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(NowayLocalized("Camera access"))
                .accessibilityValue(cameraLabel)
                if cameraStatus == .denied || cameraStatus == .restricted {
                    Divider()
                    Button {
                        NowayPreferences.openSystemSettings()
                    } label: {
                        rowLabel(NowayLocalized("Open Settings"), value: nil, systemImage: "gear")
                    }
                    .accessibilityIdentifier("settings.openCameraSettings")
                } else if cameraStatus == .notDetermined {
                    Divider()
                    Button {
                        Task {
                            _ = await AVCaptureDevice.requestAccess(for: .video)
                            cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
                        }
                    } label: {
                        rowLabel(NowayLocalized("Request access"), value: nil, systemImage: "camera")
                    }
                    .accessibilityIdentifier("settings.requestCamera")
                }
                Divider()
                HStack {
                    Label(NowayLocalized("Location"), systemImage: "location")
                    Spacer()
                    Text(locationLabel)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(NowayLocalized("Location access"))
                .accessibilityValue(locationLabel)
                if locationStatus == .denied || locationStatus == .restricted {
                    Divider()
                    Button {
                        NowayPreferences.openSystemSettings()
                    } label: {
                        rowLabel(NowayLocalized("Open Settings"), value: nil, systemImage: "gear")
                    }
                    .accessibilityIdentifier("settings.openLocationSettings")
                } else if locationStatus == .notDetermined {
                    Divider()
                    Button {
                        userLocation.requestAuthorization()
                    } label: {
                        rowLabel(NowayLocalized("Request access"), value: nil, systemImage: "location")
                    }
                    .accessibilityIdentifier("settings.requestLocation")
                }
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private var sessionSection: some View {
        VStack(spacing: 12) {
            if NowayAppleAccount.shared.connected {
                if NowayAppleAccount.shared.privateLibraryState == .ready {
                    Label(NowayLocalized("Signed in with Apple"), systemImage: "person.crop.circle.badge.checkmark")
                } else {
                    NowayPrivateLibraryNotice()
                }
                Button(NowayLocalized("Sign out")) { finishAccount(delete: false) }
                    .buttonStyle(.glass)
                Button(NowayLocalized("Delete account"), role: .destructive) { confirmDelete = true }
                    .buttonStyle(.glass)
            } else {
                Button(NowayLocalized("Back to welcome")) { dismiss(); onSignOut() }
                    .buttonStyle(.glass)
            }
            if accountError {
                Text(NowayLocalized("Couldn’t complete the account change. Check your connection and sign in again if needed."))
                    .font(.footnote)
            }
        }
        .disabled(accountBusy)
        .confirmationDialog(NowayLocalized("Delete your Noway account?"), isPresented: $confirmDelete) {
            Button(NowayLocalized("Delete account"), role: .destructive) { finishAccount(delete: true) }
            Button(NowayLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(NowayLocalized("This removes your Apple-linked Noway account and signs out all devices. Guest clips on this phone are not linked to the account."))
        }
        .padding(.vertical, 8)
    }

    private func finishAccount(delete: Bool) {
        guard !accountBusy else { return }
        accountBusy = true; accountError = false
        Task {
            defer { accountBusy = false }
            do { try await NowayAppleAccount.shared.end(delete: delete); dismiss(); onSignOut() }
            catch { accountError = true }
        }
    }

    private var cameraLabel: String {
        switch cameraStatus {
        case .authorized: NowayLocalized("Allowed")
        case .denied: NowayLocalized("Denied")
        case .restricted: NowayLocalized("Restricted")
        case .notDetermined: NowayLocalized("Not asked")
        @unknown default: NowayLocalized("Unknown")
        }
    }

    private var locationLabel: String {
        switch locationStatus {
        case .authorizedWhenInUse, .authorizedAlways: NowayLocalized("Allowed")
        case .denied: NowayLocalized("Denied")
        case .restricted: NowayLocalized("Restricted")
        case .notDetermined: NowayLocalized("Not asked")
        @unknown default: NowayLocalized("Unknown")
        }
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
