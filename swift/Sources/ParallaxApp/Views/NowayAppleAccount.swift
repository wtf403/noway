#if os(iOS)
import SwiftUI
import UIKit
import AuthenticationServices
import Security
import ParallaxKit

// MARK: - Apple Account

private final class NoAccountRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
@Observable
final class NowayAppleAccount {
    static let shared = NowayAppleAccount()
    private struct Stored: Codable { let subject: String; let session: String }
    private var saved: Stored?
    private var library = NowayOnlineLibraryGate()
    var privateResultBinding: NowayResultBinding? { library.binding }
    private var closingSession: String?
    private var refreshTicket: UUID?

    enum PrivateLibraryState: Equatable {
        case signedOut, checking, reconnect, signInAgain, ready
    }

    var privateLibraryState: PrivateLibraryState {
        guard saved != nil else { return .signedOut }
        if library.hasScopeConflict { return .signInAgain }
        if library.binding != nil { return .ready }
        return refreshTicket != nil || closingSession != nil ? .checking : .reconnect
    }

    private func bindResult(scope: String?, session: String) {
        guard saved?.session == session, closingSession != session else { return }
        let previous = library.binding?.epoch
        library.confirm(scope: scope, bearer: session)
        if previous != library.binding?.epoch {
            NowayMemoryNudge.shared.resetForAccountBoundary()
        }
    }

    private func lockLibrary() {
        library.lock()
        NowayMemoryNudge.shared.resetForAccountBoundary()
    }

    var connected: Bool { saved != nil }
    /// Only the Noway-issued opaque session; Apple identity tokens and codes
    /// are never sent to the jobs API or to a configurable processing host.
    func processingSession(method: String, endpoint: URL, base: URL) -> String? {
        guard NowayUploadOrigin.accepts(method: method, endpoint: endpoint, base: base) else { return nil }
        return privateResultBinding?.bearer
    }
    // Local capture idempotency is scoped to the current account without ever
    // including the bearer token. No Apple subject is sent to the jobs API.
    var captureAccountScope: String { saved?.subject ?? "guest" }
    private let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.wtf403.noway.apple-session",
        kSecAttrAccount as String: "current"
    ]
    private let client = URLSession(configuration: .ephemeral, delegate: NoAccountRedirects(), delegateQueue: nil)
    private let base = URL(string: "https://noway.video/v1/auth/apple")!
    // A staging Apple session must not be forwarded to the production push API.
    var usesProductionPushAuthority: Bool {
        guard let origin = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return false }
        return origin.scheme == "https" && origin.host == "noway.video"
            && (origin.port == nil || origin.port == 443)
            && origin.user == nil && origin.password == nil && origin.path == "/v1/auth/apple"
    }
    private enum Failure: Error { case unavailable, rejected, storage }
    private init() {
        var query = key
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let d = item as? Data {
            saved = try? JSONDecoder().decode(Stored.self, from: d)
        }
    }

    private func persist(_ value: Stored) throws {
        let data = try JSONEncoder().encode(value)
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let update = SecItemUpdate(key as CFDictionary, attrs as CFDictionary)
        if update == errSecItemNotFound {
            guard SecItemAdd(key.merging(attrs) { _, rhs in rhs } as CFDictionary, nil) == errSecSuccess
            else { throw Failure.storage }
        } else if update != errSecSuccess { throw Failure.storage }
        if saved?.session != value.session || saved?.subject != value.subject {
            lockLibrary()
            library = NowayOnlineLibraryGate()
            refreshTicket = nil
        }
        saved = value
    }
    private func clear() throws {
        refreshTicket = nil
        lockLibrary()
        let result = SecItemDelete(key as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw Failure.storage }
        saved = nil
        library = NowayOnlineLibraryGate()
    }
    private func request(_ path: String, _ method: String, body: [String: String]? = nil,
                         session: String? = nil) async throws -> Data {
        try await response(path, method, body: body, session: session).0
    }
    private func response(_ path: String, _ method: String, body: [String: String]? = nil,
                          session: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = method
        r.timeoutInterval = 15
        r.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            r.httpBody = try JSONEncoder().encode(body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let session { r.setValue("Bearer " + session, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await client.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw Failure.unavailable }
        if http.statusCode == 401 { throw Failure.rejected }
        guard (200..<300).contains(http.statusCode) else { throw Failure.unavailable }
        return (data, http)
    }
    func challenge() async throws -> String {
        struct Challenge: Decodable { let nonce: String }
        let nonce = try JSONDecoder().decode(Challenge.self, from: await request("challenge", "POST")).nonce
        guard (30...128).contains(nonce.utf8.count) else { throw Failure.unavailable }
        return nonce
    }
    func signIn(_ credential: ASAuthorizationAppleIDCredential, nonce: String) async throws {
        guard let identity = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) }),
              let code = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) }),
              !credential.user.isEmpty else { throw Failure.rejected }
        struct Result: Decodable { let session: String; let accountScope: String? }
        let d = try await request("session", "POST", body: ["identity": identity, "code": code, "nonce": nonce])
        let result = try JSONDecoder().decode(Result.self, from: d)
        let token = result.session
        do {
            guard !token.isEmpty, NowayResultBinding(scope: result.accountScope, bearer: token) != nil
            else { throw Failure.unavailable }
            try persist(Stored(subject: credential.user, session: token))
            bindResult(scope: result.accountScope, session: token)
        }
        catch {
            _ = try? await request("session", "DELETE", session: token)
            throw error
        }
    }
    func end(delete: Bool) async throws {
        guard closingSession == nil, let snapshot = saved else { return }
        closingSession = snapshot.session
        defer { if closingSession == snapshot.session { closingSession = nil } }
        refreshTicket = nil
        lockLibrary()
        do { _ = try await request(delete ? "account" : "session", "DELETE", session: snapshot.session) }
        catch Failure.rejected {
            if saved?.session == snapshot.session { try clear() }
            if delete { throw Failure.rejected }
            return
        }
        if saved?.session == snapshot.session { try clear() }
    }
    func refresh() async {
        guard refreshTicket == nil, closingSession == nil, let snapshot = saved else { return }
        let ticket = UUID()
        refreshTicket = ticket
        defer { if refreshTicket == ticket { refreshTicket = nil } }
        func stillCurrent() -> Bool { refreshTicket == ticket && saved?.session == snapshot.session }
        do {
            let state = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: snapshot.subject)
            guard stillCurrent() else { return }
            if [.revoked, .notFound, .transferred].contains(state) {
                // Hide this library immediately; do not wait on the cleanup call.
                try clear()
                _ = try? await request("session", "DELETE", session: snapshot.session)
                return
            }
            guard state == .authorized else { lockLibrary(); return }
            let (_, http) = try await response("session", "GET", session: snapshot.session)
            guard stillCurrent() else { return }
            bindResult(scope: http.statusCode == 204 ? http.value(forHTTPHeaderField: "X-Noway-Account-Scope") : nil,
                       session: snapshot.session)
        } catch Failure.rejected {
            if stillCurrent() { try? clear() }
        } catch {
            // A transient failure is retryable, not a logout or a new proof.
            if stillCurrent() && !Task.isCancelled { lockLibrary() }
        }
    }
}

/// AuthenticationServices supplies the native button on both the first attempt
/// and retries. Unlike SwiftUI's synchronous onRequest callback, the UIKit
/// action can wait for a fresh server nonce before showing Apple's sheet.
struct NowayAppleSignIn: View {
    @Environment(\.colorScheme) private var scheme
    @State private var flow = NowayAppleSignInFlow()

    var body: some View {
        let restoring = NowayAppleAccount.shared.privateLibraryState == .checking
        let busy = flow.busy || restoring
        VStack(spacing: 8) {
            NativeAppleButton(style: scheme == .dark ? .white : .black, busy: busy) { window in
                flow.start(in: window)
            }
            .id(scheme)
            .frame(height: 50)
            // Reserve the status line at all times. Otherwise the spinner or
            // notice changes the block's height and the flexible artwork above
            // it shrinks, shifting the whole illustration up on the first tap.
            ZStack {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(NowayLocalized("Signing in…"))
                } else if let notice = flow.notice {
                    Text(NowayLocalized(notice))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(height: 16)
        }
    }
}

private struct NativeAppleButton: UIViewRepresentable {
    let style: ASAuthorizationAppleIDButton.Style
    let busy: Bool
    let onTap: (UIWindow) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onTap: (UIWindow) -> Void
        init(onTap: @escaping (UIWindow) -> Void) { self.onTap = onTap }
        @objc func tapped(_ sender: ASAuthorizationAppleIDButton) {
            if let window = sender.window { onTap(window) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(authorizationButtonType: .signIn, authorizationButtonStyle: style)
        button.cornerRadius = 12
        button.accessibilityIdentifier = "noway.apple.signin"
        button.addTarget(context.coordinator, action: #selector(Coordinator.tapped(_:)), for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: ASAuthorizationAppleIDButton, context: Context) {
        context.coordinator.onTap = onTap
        button.isEnabled = !busy
    }
}

@MainActor
@Observable
private final class NowayAppleSignInFlow {
    private(set) var busy = false
    private(set) var notice: String?
    private var authorization: NativeAppleAuthorization?

    func start(in window: UIWindow) {
        guard !busy else { return }
        busy = true
        notice = nil
        Task {
            let account = NowayAppleAccount.shared
            // A transient failure must not replace an existing Apple session.
            if account.privateLibraryState == .reconnect || account.privateLibraryState == .checking {
                await account.refresh()
                if account.privateLibraryState == .ready {
                    busy = false
                    return
                }
                guard account.privateLibraryState != .checking, account.privateLibraryState != .reconnect else {
                    busy = false
                    notice = "Can’t verify your account right now."
                    return
                }
            }
            do {
                let nonce = try await account.challenge()
                guard let scene = window.windowScene, scene.activationState == .foregroundActive else {
                    busy = false
                    return
                }
                let request = ASAuthorizationAppleIDProvider().createRequest()
                request.nonce = nonce
                request.state = nonce
                request.requestedScopes = [] // No name or email needed.
                let attempt = NativeAppleAuthorization(window: window, request: request) { [weak self] result in
                    self?.complete(result, nonce: nonce)
                }
                authorization = attempt
                attempt.perform()
            } catch {
                busy = false
                notice = "Sign-in is unavailable right now."
            }
        }
    }

    private func complete(_ result: Result<ASAuthorization, any Error>, nonce: String) {
        guard authorization != nil else { return }
        authorization = nil
        switch result {
        case .failure(let error):
            busy = false
            if (error as? ASAuthorizationError)?.code != .canceled {
                notice = "Apple sign-in didn’t finish. Try again."
            }
        case .success(let auth):
            guard let credential = auth.credential as? ASAuthorizationAppleIDCredential, credential.state == nonce else {
                busy = false
                notice = "Apple sign-in didn’t finish. Try again."
                return
            }
            Task {
                defer { busy = false }
                do {
                    try await NowayAppleAccount.shared.signIn(credential, nonce: nonce)
                } catch {
                    notice = "Apple sign-in didn’t finish. Try again."
                }
            }
        }
    }
}

@MainActor
private final class NativeAppleAuthorization: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private let window: UIWindow
    private let controller: ASAuthorizationController
    private let onComplete: (Result<ASAuthorization, any Error>) -> Void

    init(window: UIWindow, request: ASAuthorizationAppleIDRequest,
         onComplete: @escaping (Result<ASAuthorization, any Error>) -> Void) {
        self.window = window
        self.controller = ASAuthorizationController(authorizationRequests: [request])
        self.onComplete = onComplete
        super.init()
        controller.delegate = self
        controller.presentationContextProvider = self
    }

    func perform() { controller.performRequests() }
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        onComplete(.success(authorization))
    }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        onComplete(.failure(error))
    }
}
#endif
