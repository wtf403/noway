#if os(iOS)
import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

/// A local nudge may be earned by a current library, but the notification
/// itself must never expose a memory outside the signed-in app.
struct NowayLocalNudgeGate {
    static let reminder = "noway.memory-nudge.v2"
    static let obsolete = ["noway.memory-nudge", "noway.memory-nudge.preview"]
    static var ownedIDs: [String] { [reminder] + obsolete }
    static let titleKey = "Take a look"
    static let bodyKey = "Open NoWay to revisit your memories."

    private var eligibleEpoch: UUID?

    mutating func register(_ epoch: UUID?) { eligibleEpoch = epoch }

    func allows(_ currentEpoch: UUID?) -> Bool {
        guard let currentEpoch else { return false }
        return eligibleEpoch == currentEpoch
    }
}

/// Local "take a look" nudges for memories.
///
/// A nudge is a local notification, so it works in a development build
/// without push entitlements or a server. It is scheduled only after a
/// foreground session of at least five seconds, two seconds after the app goes
/// to the background, and is withdrawn if the app comes back before it fires.
@MainActor
@Observable
final class NowayMemoryNudge {
    static let shared = NowayMemoryNudge()

    enum Authorization: Equatable {
        case notAsked
        case allowed
        case quiet
        case denied

        var canDeliver: Bool { self == .allowed || self == .quiet }
    }

    static let threadIdentifier = "noway.memories"
    nonisolated static let memoryKey = "memoryKey"

    private(set) var authorization: Authorization = .notAsked
    @ObservationIgnored private var gate = NowayLocalNudgeGate()

    /// When the current foreground stretch began. Nil while backgrounded.
    @ObservationIgnored private var activeSince: Date?
    /// Foreground time needed before leaving the app earns a nudge.
    @ObservationIgnored private let minimumActiveTime: TimeInterval = 5
    /// Delay between leaving the app and the nudge.
    @ObservationIgnored private let reminderDelay: TimeInterval = 2

    private init() {}

    /// Whether memory nudges are allowed. Stored per install, off until it is
    /// turned on in Developer settings.
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: NowayPreferences.Key.memoryNudges)
    }

    var authorizationLabel: String {
        switch authorization {
        case .notAsked: NowayLocalized("Not asked")
        case .allowed: NowayLocalized("Allowed")
        case .quiet: NowayLocalized("Quiet")
        case .denied: NowayLocalized("Denied")
        }
    }

    /// Registered by the mounted gallery only after current identity proof.
    func register(_ epoch: UUID?) {
        gate.register(epoch)
        if epoch == nil { cancelPendingReminder() }
    }

    func resetForAccountBoundary() {
        activeSince = nil
        register(nil)
    }

    func mayPresentCurrentReminder() -> Bool {
        gate.allows(NowayAppleAccount.shared.privateResultBinding?.epoch)
    }

    /// Tracks foreground time and schedules or withdraws the nudge.
    func handle(_ phase: ScenePhase, now: Date = .now) {
        switch phase {
        case .active:
            activeSince = now
            cancelPendingReminder()
        case .inactive:
            break
        case .background:
            let elapsed = activeSince.map { now.timeIntervalSince($0) } ?? 0
            activeSince = nil
            guard elapsed >= minimumActiveTime else { return }
            scheduleReminder()
        @unknown default:
            break
        }
    }

    func refreshAuthorization() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorization = Self.authorization(from: settings.authorizationStatus)
    }

    /// Asks once, and only while the app is on screen: iOS cannot show the
    /// permission alert from the background. Automatic callers keep the
    /// nudge switch as consent; the explicit "Request access" row passes
    /// `explicit: true` because the person tapped it.
    func requestAuthorizationIfNeeded(explicit: Bool = false) async {
        await refreshAuthorization()
        guard explicit || Self.isEnabled, authorization == .notAsked else { return }
        _ = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])
        await refreshAuthorization()
    }

    /// Drops a scheduled nudge, e.g. when the switch is turned off.
    func cancelScheduledReminder() {
        cancelPendingReminder()
    }

    private func scheduleReminder() {
        guard Self.isEnabled, authorization.canDeliver, mayPresentCurrentReminder() else { return }
        let content = UNMutableNotificationContent()
        let language = NowayLanguage.resolvedFromDefaults()
        content.title = NowayStrings.localized(NowayLocalNudgeGate.titleKey, language: language)
        content.body = NowayStrings.localized(NowayLocalNudgeGate.bodyKey, language: language)
        content.sound = .default
        content.threadIdentifier = Self.threadIdentifier
        content.interruptionLevel = .active
        // Intentionally no memory route, title/description, city or attachment.
        let request = UNNotificationRequest(
            identifier: NowayLocalNudgeGate.reminder,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: reminderDelay, repeats: false)
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func cancelPendingReminder() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: NowayLocalNudgeGate.ownedIDs)
        center.removeDeliveredNotifications(withIdentifiers: NowayLocalNudgeGate.ownedIDs)
    }

    private static func authorization(from status: UNAuthorizationStatus) -> Authorization {
        switch status {
        case .notDetermined: .notAsked
        case .authorized: .allowed
        case .provisional, .ephemeral: .quiet
        case .denied: .denied
        @unknown default: .notAsked
        }
    }

}

/// Routes notification taps into the app's existing navigation request, and
/// lets a nudge banner show while the app is in front (needed for Preview).
final class NowayNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Sweep only our reminder IDs, including old personalized requests
        // that may have survived an upgrade or a terminated session.
        NowayMemoryNudge.shared.resetForAccountBoundary()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        NowayRemotePush.shared.received(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        NowayRemotePush.shared.registrationFailed()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let request = notification.request
        if !(request.trigger is UNPushNotificationTrigger),
           NowayLocalNudgeGate.ownedIDs.contains(request.identifier) {
            guard request.identifier == NowayLocalNudgeGate.reminder,
                  await NowayMemoryNudge.shared.mayPresentCurrentReminder() else { return [] }
        }
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request
        guard !(request.trigger is UNPushNotificationTrigger),
              !NowayLocalNudgeGate.ownedIDs.contains(request.identifier) else { return }
        let key = request.content.userInfo[NowayMemoryNudge.memoryKey] as? String
        guard let key else { return }
        await MainActor.run {
            NowayNavigationRequest.shared.memoryRequest = key
        }
    }
}


/// The app has no push provider credential. Only an account-bound bearer and
/// this installation's token go to the fixed, first-party HTTPS endpoint.
private final class NowayPushNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum NowayPushWire {
    static func tokenString(_ data: Data) -> String? {
        // APNs tokens are opaque and their length can change; don't assume 32 bytes.
        guard !data.isEmpty, data.count <= 256 else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    struct Mutation: Encodable {
        let revision: Int
        let token: String?
    }

    static func request(installation: UUID, bearer: String, method: String,
                        mutation: Mutation? = nil) throws -> URLRequest {
        precondition(["GET", "PUT", "DELETE"].contains(method))
        let endpoint = URL(string: "https://noway.video/v1/me/push-installations")!
            .appendingPathComponent(installation.uuidString.lowercased())
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = method
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        if let mutation {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(mutation)
        }
        return request
    }

    static func supportsDelivery(_ response: HTTPURLResponse) -> Bool {
        response.statusCode == 204 && response.value(forHTTPHeaderField: "X-Noway-Push-Enabled") == "1"
    }
}

@MainActor
@Observable
final class NowayRemotePush {
    static let shared = NowayRemotePush()
    static var includedInBuild: Bool {
        #if NOWAY_REMOTE_PUSH
        Bundle.main.bundleIdentifier == "com.wtf403.noway"
        #else
        false
        #endif
    }

    enum State: Equatable {
        case off, checking, unavailable, permissionDenied, registering, enabled, stopping
    }

    private(set) var state = State.off
    private let defaults = UserDefaults.standard
    private static let installationKey = "noway.push.installation"
    private static let scopeKey = "noway.push.optInScope"
    private static let pendingDisableKey = "noway.push.pendingDisableScope"
    private static let revisionKey = "noway.push.revision"
    private let client = URLSession(configuration: .ephemeral, delegate: NowayPushNoRedirects(), delegateQueue: nil)
    private var operation: UUID?
    private var registration: UUID?
    private var registrationAttempt: UUID?
    private var registeredEpoch: UUID?

    private init() {}

    private var binding: NowayResultBinding? {
        let account = NowayAppleAccount.shared
        return Self.includedInBuild && account.usesProductionPushAuthority ? account.privateResultBinding : nil
    }

    var optedIn: Bool {
        guard let binding else { return false }
        return defaults.string(forKey: Self.scopeKey) == binding.scope
    }

    private var installation: UUID {
        if let value = defaults.string(forKey: Self.installationKey), let saved = UUID(uuidString: value) {
            return saved
        }
        let created = UUID()
        defaults.set(created.uuidString, forKey: Self.installationKey)
        return created
    }

    private func nextRevision() -> Int {
        let next = defaults.integer(forKey: Self.revisionKey) + 1
        defaults.set(next, forKey: Self.revisionKey)
        return next
    }

    private func perform(_ method: String, as owner: NowayResultBinding,
                         _ mutation: NowayPushWire.Mutation? = nil) async -> HTTPURLResponse? {
        guard let request = try? NowayPushWire.request(installation: installation, bearer: owner.bearer,
                                                       method: method, mutation: mutation),
              let (_, response) = try? await client.data(for: request)
        else { return nil }
        return response as? HTTPURLResponse
    }

    private func matches(_ owner: NowayResultBinding, _ ticket: UUID) -> Bool {
        binding?.epoch == owner.epoch && operation == ticket
    }

    /// This method is called from an explicit Preferences action only when
    /// prompt is true. First launch or foreground refresh never prompts users.
    func refresh(prompt: Bool = false) async {
        guard let owner = binding else {
            if Self.includedInBuild {
                operation = nil
                registration = nil
                registeredEpoch = nil
                registrationAttempt = nil
                UIApplication.shared.unregisterForRemoteNotifications()
            }
            state = .off
            return
        }
        if !prompt && (operation != nil || registration == owner.epoch) { return }
        if !prompt && !optedIn {
            if defaults.string(forKey: Self.pendingDisableKey) == owner.scope {
                await disable()
            } else {
                state = .off
            }
            return
        }
        let ticket = UUID()
        operation = ticket
        defer { if operation == ticket { operation = nil } }
        state = .checking
        let consentBefore = optedIn
        let response = await perform("GET", as: owner)
        guard matches(owner, ticket) else { return }
        guard let response, NowayPushWire.supportsDelivery(response) else {
            state = .unavailable
            return
        }
        let center = UNUserNotificationCenter.current()
        var settings = await center.notificationSettings()
        guard matches(owner, ticket) else { return }
        if prompt, settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            guard matches(owner, ticket) else { return }
            settings = await center.notificationSettings()
            guard matches(owner, ticket) else { return }
        }
        guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else {
            if consentBefore { await disable() }
            if binding?.epoch == owner.epoch {
                state = settings.authorizationStatus == .denied ? .permissionDenied : .off
            }
            return
        }
        if prompt { defaults.set(owner.scope, forKey: Self.scopeKey) }
        guard optedIn else { state = .off; return }
        if registeredEpoch == owner.epoch, !prompt {
            state = .enabled
            return
        }
        let attempt = UUID()
        let epoch = owner.epoch
        registration = epoch
        registrationAttempt = attempt
        state = .registering
        UIApplication.shared.registerForRemoteNotifications()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, self.registrationAttempt == attempt, self.binding?.epoch == epoch else { return }
            self.registration = nil
            self.registrationAttempt = nil
            self.state = .unavailable
        }
    }

    func received(_ tokenData: Data) {
        guard let owner = binding, optedIn,
              registration == owner.epoch || registeredEpoch == owner.epoch,
              let token = NowayPushWire.tokenString(tokenData) else { return }
        registration = nil
        registrationAttempt = nil
        let ticket = UUID()
        operation = ticket
        state = .registering
        let revision = nextRevision()
        Task {
            defer { if operation == ticket { operation = nil } }
            guard matches(owner, ticket), optedIn else { return }
            let response = await perform("PUT", as: owner, .init(revision: revision, token: token))
            guard matches(owner, ticket), optedIn else { return }
            if response?.statusCode == 204 {
                registeredEpoch = owner.epoch
                state = .enabled
            } else {
                registeredEpoch = nil
                state = .unavailable
            }
        }
    }

    func registrationFailed() {
        guard let owner = binding, registration == owner.epoch else { return }
        registration = nil
        registrationAttempt = nil
        state = .unavailable
    }

    /// Unregister locally immediately and retry the authenticated remote cleanup
    /// on foreground if it fails. Server-side session deletion must also revoke.
    func disable() async {
        guard let owner = binding else { return }
        let ticket = UUID()
        operation = ticket
        defer { if operation == ticket { operation = nil } }
        registration = nil
        registeredEpoch = nil
        registrationAttempt = nil
        defaults.removeObject(forKey: Self.scopeKey)
        defaults.set(owner.scope, forKey: Self.pendingDisableKey)
        UIApplication.shared.unregisterForRemoteNotifications()
        state = .stopping
        let response = await perform("DELETE", as: owner, .init(revision: nextRevision(), token: nil))
        guard matches(owner, ticket) else { return }
        if response?.statusCode == 204 {
            defaults.removeObject(forKey: Self.pendingDisableKey)
            state = .off
        } else {
            state = .unavailable
        }
    }
}

struct NowayRemotePushSettings: View {
    private let push = NowayRemotePush.shared

    private var status: String {
        switch push.state {
        case .off: NowayLocalized("Off")
        case .checking, .registering, .stopping: NowayLocalized("Updating notifications…")
        case .unavailable: NowayLocalized("Push setup hasn’t been confirmed. Try again when connected.")
        case .permissionDenied: NowayLocalized("Allow notifications in iPhone Settings first.")
        case .enabled: NowayLocalized("On")
        }
    }

    var body: some View {
        if NowayRemotePush.includedInBuild,
           NowayAppleAccount.shared.usesProductionPushAuthority,
           NowayAppleAccount.shared.privateResultBinding != nil {
            VStack(alignment: .leading, spacing: 8) {
                Label(NowayLocalized("Memory ready notifications"), systemImage: "bell")
                    .font(.headline)
                Text(status).font(.caption).foregroundStyle(.secondary)
                if push.state == .permissionDenied {
                    Button(NowayLocalized("Open Settings")) { NowayPreferences.openSystemSettings() }
                        .buttonStyle(.glass)
                } else {
                    Button(NowayLocalized(push.optedIn ? "Turn off notifications" : "Turn on notifications")) {
                        Task {
                            if push.optedIn { await push.disable() } else { await push.refresh(prompt: true) }
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled([.checking, .registering, .stopping].contains(push.state))
                    .accessibilityIdentifier("settings.remote-notifications")
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
            .task { await push.refresh() }
        }
    }
}

#endif
