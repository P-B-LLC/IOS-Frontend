import AppAuth
import CryptoKit
import Foundation
import Security
import UIKit

/// This simulator pilot has its own grant. It never uses Rytivo sign-in, an
/// embedded web view, a client secret, or a backend callback for Google.
@MainActor
final class GoogleCalendarOAuth: GoogleCalendarConnection {
    private static let scopes = [
        "https://www.googleapis.com/auth/calendar.events.readonly",
        "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
    ]
    private static let endpoints = OIDServiceConfiguration(
        authorizationEndpoint: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
        tokenEndpoint: URL(string: "https://oauth2.googleapis.com/token")!
    )
    private struct StoredGrant: Codable {
        let state: Data
        let preferences: GoogleCalendarPreferences
    }

    private let client: String?
    private let redirect: URL?
    private var storage: GoogleCalendarVault?
    private var state: OIDAuthState?
    private var preferences = GoogleCalendarPreferences()
    private var session: OIDExternalUserAgentSession?
    private var deadline: Task<Void, Never>?
    private var pending: CheckedContinuation<Void, Error>?
    private var attempt: UUID?
    var configured: Bool { client != nil && redirect != nil }

    init() {
        #if DEBUG && targetEnvironment(simulator) && !RYTIVO_CALENDAR_LAB
        if let id = Bundle.main.object(forInfoDictionaryKey: "RYTIVO_GOOGLE_CLIENT_ID") as? String,
           id.range(of: #"^[0-9]+-[a-z0-9]+(-[a-z0-9]+)*\.apps\.googleusercontent\.com$"#,
                    options: .regularExpression) != nil,
           let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]],
           let schemes = types.first?["CFBundleURLSchemes"] as? [String] {
            let scheme = id.split(separator: ".").reversed().joined(separator: ".")
            if schemes == [scheme], let callback = URL(string: scheme + ":/oauth2callback") {
                client = id
                redirect = callback
                return
            }
        }
        #endif
        client = nil
        redirect = nil
    }

    private func valid(_ grant: OIDAuthState) -> Bool {
        let request = grant.lastAuthorizationResponse.request
        let granted = Set((grant.scope ?? "").split(separator: " ").map(String.init))
        return grant.isAuthorized && request.clientID == client && request.redirectURL == redirect
            && request.configuration.tokenEndpoint == Self.endpoints.tokenEndpoint
            && Set(Self.scopes).isSubset(of: granted)
    }

    func activate(_ owner: Int, origin: String) throws -> GoogleCalendarPreferences? {
        endSession()
        guard let client else { return nil }
        let vault = GoogleCalendarVault(owner: owner, origin: origin, client: client)
        storage = vault
        guard let data = try vault.read() else { return nil }
        guard let record = try? JSONDecoder().decode(StoredGrant.self, from: data),
              let restored = try? NSKeyedUnarchiver.unarchivedObject(ofClass: OIDAuthState.self, from: record.state),
              valid(restored), record.preferences.selected.count <= 8 else {
            try vault.delete()
            throw GoogleCalendarIssue.reconnect
        }
        state = restored
        preferences = record.preferences
        return preferences
    }

    func authorize() async throws {
        guard session == nil, pending == nil, storage != nil, let client, let redirect,
              var presenter = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController
        else { throw GoogleCalendarIssue.unavailable }
        while let shown = presenter.presentedViewController { presenter = shown }
        // This AppAuth initializer supplies random state and S256 PKCE.
        let request = OIDAuthorizationRequest(configuration: Self.endpoints, clientId: client,
            clientSecret: nil, scopes: Self.scopes, redirectURL: redirect, responseType: OIDResponseTypeCode,
            additionalParameters: ["prompt": "select_account consent", "access_type": "offline"])
        let id = UUID()
        attempt = id
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                if self?.attempt == id { self?.cancelAuthorization() }
            }
            session = OIDAuthState.authState(byPresenting: request, presenting: presenter) { [weak self] grant, error in
                Task { @MainActor in self?.finish(id, grant: grant, error: error as NSError?) }
            }
        }
    }

    private func finish(_ id: UUID, grant: OIDAuthState?, error: NSError?) {
        guard attempt == id, let result = pending else { return }
        attempt = nil
        pending = nil
        session = nil
        deadline?.cancel()
        deadline = nil
        guard let grant else {
            let cancelled = error?.domain == OIDGeneralErrorDomain && [-3, -4].contains(error?.code ?? 0)
            let denied = error?.domain == OIDOAuthAuthorizationErrorDomain
            let failure: GoogleCalendarIssue = cancelled ? .cancelled : (denied ? .permission : .unavailable)
            result.resume(throwing: failure)
            return
        }
        guard valid(grant) else {
            result.resume(throwing: GoogleCalendarIssue.permission)
            return
        }
        state = grant
        do {
            try save(GoogleCalendarPreferences())
            result.resume()
        } catch {
            state = nil
            result.resume(throwing: GoogleCalendarIssue.storage)
        }
    }

    func handleRedirect(_ url: URL) {
        guard attempt != nil, let session, let redirect, url.scheme == redirect.scheme,
              url.host == nil, url.path == redirect.path, url.fragment == nil else { return }
        // AppAuth also validates the redirect and state before exchanging the code.
        try? session.resumeExternalUserAgentFlow(url)
    }

    private func cancelAuthorization() {
        attempt = nil
        deadline?.cancel()
        deadline = nil
        let current = session
        session = nil
        let result = pending
        pending = nil
        current?.cancel()
        result?.resume(throwing: GoogleCalendarIssue.cancelled)
    }

    func token(refresh: Bool) async throws -> String {
        guard let current = state, valid(current) else { throw GoogleCalendarIssue.reconnect }
        if refresh {
            guard current.refreshToken != nil else { throw GoogleCalendarIssue.reconnect }
            current.setNeedsTokenRefresh()
        }
        let previous = current.lastTokenResponse
        let token: String = try await withCheckedThrowingContinuation { result in
            current.performAction { value, _, error in
                if let value, !value.isEmpty {
                    result.resume(returning: value)
                } else {
                    let rejected = (error as NSError?)?.domain == OIDOAuthTokenErrorDomain || current.refreshToken == nil
                    result.resume(throwing: rejected ? GoogleCalendarIssue.reconnect : .unavailable)
                }
            }
        }
        guard state === current else { throw CancellationError() }
        guard valid(current) else { throw GoogleCalendarIssue.reconnect }
        if previous !== current.lastTokenResponse { try save(preferences) }
        return token
    }

    func save(_ preferences: GoogleCalendarPreferences) throws {
        guard let state, let storage else { throw GoogleCalendarIssue.storage }
        self.preferences = preferences
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: true)
            try storage.write(JSONEncoder().encode(StoredGrant(state: data, preferences: preferences)))
        } catch {
            // A previous, less private selection must never be restored after a failed save.
            try? storage.delete()
            throw GoogleCalendarIssue.storage
        }
    }

    func endSession() {
        cancelAuthorization()
        state = nil
        storage = nil
        preferences = GoogleCalendarPreferences()
    }

    func remove() throws -> String? {
        cancelAuthorization()
        let token = state?.refreshToken ?? state?.lastTokenResponse?.accessToken
        state = nil
        preferences = GoogleCalendarPreferences()
        try storage?.delete()
        return token
    }

    func revoke(_ credential: String) async -> Bool {
        guard let encoded = credential.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return false }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(("token=" + encoded).utf8)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        let transient = URLSession(configuration: config)
        defer { transient.invalidateAndCancel() }
        guard let (_, response) = try? await transient.data(for: request, delegate: NoRevokeRedirect()),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }
}

private nonisolated final class NoRevokeRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSession, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The only preference outside Keychain is a deletion fence, never an account
/// ID, credential, event or calendar selection. Signing out drops active state.
private struct GoogleCalendarVault {
    let key: String
    init(owner: Int, origin: String, client: String) {
        let identity = Data("\(owner)\n\(origin)\n\(client)".utf8)
        key = Data(SHA256.hash(data: identity)).base64EncodedString()
    }
    var fence: String { "GoogleCalendar.removal." + key }
    var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.pbllc.rytivo.calendar.google.v1", kSecAttrAccount as String: key]
    }
    func read() throws -> Data? {
        if UserDefaults.standard.bool(forKey: fence) { try delete(); return nil }
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw GoogleCalendarIssue.storage }
        return data
    }
    func write(_ data: Data) throws {
        let attributes = [kSecValueData as String: data] as CFDictionary
        var status = SecItemUpdate(query as CFDictionary, attributes)
        if status == errSecItemNotFound {
            var add = query
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GoogleCalendarIssue.storage }
        UserDefaults.standard.removeObject(forKey: fence)
    }
    func delete() throws {
        UserDefaults.standard.set(true, forKey: fence)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GoogleCalendarIssue.storage }
        UserDefaults.standard.removeObject(forKey: fence)
    }
}
