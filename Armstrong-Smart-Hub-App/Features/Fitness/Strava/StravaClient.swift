import AuthenticationServices
import Foundation
import UIKit

/// Strava's API, straight from the phone (developers.strava.com/docs).
///
/// Setup, once: make an API application at strava.com/settings/api, set its Authorization
/// Callback Domain to `localhost`, then paste its Client ID and Client Secret into
/// Account › Strava and tap Connect. Both live in the Keychain, never in the repo (it's public).
///
/// - Sign-in: `https://www.strava.com/oauth/mobile/authorize` in a system sheet, redirecting to
///   `armstronghub://localhost/strava` (the app's own scheme; the host has to be the callback domain).
///   Scopes `activity:write` (uploads, manual activities, edits) and `activity:read_all`
///   (reading back an upload's activity, including Only Me ones).
/// - Tokens: access tokens last 6 hours. Strava has no PKCE, so the code and every refresh go to
///   `/oauth/token` with the client secret. Refresh tokens rotate: the newest one is always kept.
/// - Posting: a watch activity goes up as its own FIT file (`POST /uploads`, then `GET /uploads/{id}`
///   until it has an activity id), exactly as Garmin Connect sends it. A workout logged only in the
///   app, with no watch file, becomes a manual activity (`POST /activities`). Edits after that are
///   `PUT /activities/{id}`.
/// - Photos can't be added through the public API; the share card is saved to Photos instead.
@MainActor
@Observable
final class Strava {
    static let shared = Strava()

    static let redirectURI = "armstronghub://localhost/strava"
    static let callbackScheme = "armstronghub"
    static let scopes = "read,activity:write,activity:read_all"

    struct Credentials: Codable, Equatable {
        var clientId: String
        var clientSecret: String
    }

    struct Session: Codable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date
        var athleteName: String?
        var athleteId: Int?
    }

    enum Failure: LocalizedError {
        case notSetUp, notConnected, cancelled
        case strava(String)

        var errorDescription: String? {
            switch self {
            case .notSetUp: "Add your Strava Client ID and Secret in Account › Strava first."
            case .notConnected: "Connect Strava in Account › Strava first."
            case .cancelled: "Strava sign-in was cancelled."
            case let .strava(message): message
            }
        }
    }

    private(set) var credentials: Credentials?
    private(set) var session: Session?

    var isSetUp: Bool { credentials != nil }
    var isConnected: Bool { session != nil }

    private static let credentialsKey = "strava.credentials"
    private static let sessionKey = "strava.session"
    private static let api = URL(string: "https://www.strava.com/api/v3")!

    private init() {
        credentials = Self.load(Self.credentialsKey)
        session = Self.load(Self.sessionKey)
    }

    // MARK: Setup

    func setCredentials(clientId: String, clientSecret: String) {
        let id = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !secret.isEmpty else {
            credentials = nil
            Keychain.delete(Self.credentialsKey)
            return
        }
        let new = Credentials(clientId: id, clientSecret: secret)
        // A different app's tokens don't work with the new one.
        if new != credentials { disconnectLocally() }
        credentials = new
        Self.store(new, Self.credentialsKey)
    }

    /// Signs in to Strava in a system sheet and keeps the tokens.
    func connect() async throws {
        guard let credentials else { throw Failure.notSetUp }
        let state = UUID().uuidString
        var url = URLComponents(string: "https://www.strava.com/oauth/mobile/authorize")!
        url.queryItems = [
            .init(name: "client_id", value: credentials.clientId),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "approval_prompt", value: "auto"),
            .init(name: "scope", value: Self.scopes),
            .init(name: "state", value: state),
        ]
        let callback = try await authenticate(url.url!)
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = items.first(where: { $0.name == "error" })?.value {
            throw Failure.strava(error == "access_denied" ? "Strava access wasn't allowed." : "Strava said: \(error)")
        }
        guard items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value else {
            throw Failure.strava("Strava didn't send a sign-in code.")
        }
        let granted = items.first(where: { $0.name == "scope" })?.value ?? ""
        guard granted.contains("activity:write") else {
            throw Failure.strava("Strava needs permission to upload activities. Connect again and leave that box ticked.")
        }
        try await token(["grant_type": "authorization_code", "code": code])
    }

    func disconnect() async {
        if let token = session?.accessToken {
            var request = URLRequest(url: URL(string: "https://www.strava.com/oauth/deauthorize")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            _ = try? await URLSession.shared.data(for: request)
        }
        disconnectLocally()
    }

    private func disconnectLocally() {
        session = nil
        Keychain.delete(Self.sessionKey)
    }

    // MARK: Tokens

    private struct TokenReply: Decodable {
        var access_token: String
        var refresh_token: String
        var expires_at: Double
        var athlete: Athlete?
        struct Athlete: Decodable { var id: Int?; var firstname: String?; var lastname: String? }
    }

    private func token(_ fields: [String: String]) async throws {
        guard let credentials else { throw Failure.notSetUp }
        var request = URLRequest(url: URL(string: "https://www.strava.com/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(fields.merging(["client_id": credentials.clientId, "client_secret": credentials.clientSecret]) { a, _ in a })
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            if (response as? HTTPURLResponse)?.statusCode == 400 || (response as? HTTPURLResponse)?.statusCode == 401, fields["grant_type"] == "refresh_token" {
                // The refresh token was revoked (disconnected on strava.com); sign in again.
                disconnectLocally()
                throw Failure.notConnected
            }
            throw Failure.strava(Self.message(data) ?? "Strava wouldn't sign in. Check the Client ID and Secret.")
        }
        let reply = try JSONDecoder().decode(TokenReply.self, from: data)
        let name = [reply.athlete?.firstname, reply.athlete?.lastname].compactMap { $0 }.joined(separator: " ")
        let new = Session(accessToken: reply.access_token, refreshToken: reply.refresh_token,
                          expiresAt: Date(timeIntervalSince1970: reply.expires_at),
                          athleteName: name.isEmpty ? session?.athleteName : name,
                          athleteId: reply.athlete?.id ?? session?.athleteId)
        session = new
        Self.store(new, Self.sessionKey)
    }

    /// A token good for at least the next 10 minutes, refreshed when it isn't.
    private func accessToken() async throws -> String {
        guard let session else { throw Failure.notConnected }
        if session.expiresAt.timeIntervalSinceNow > 10 * 60 { return session.accessToken }
        try await token(["grant_type": "refresh_token", "refresh_token": session.refreshToken])
        guard let fresh = self.session else { throw Failure.notConnected }
        return fresh.accessToken
    }

    // MARK: Activities

    struct Upload: Decodable {
        var id_str: String?
        var error: String?
        var status: String?
        var activity_id: Int?
    }

    struct Activity: Decodable {
        var id: Int
        var name: String?
    }

    struct Details: Equatable {
        var name: String
        var description: String
        var sportType: String
        var trainer: Bool
        var commute: Bool
        var hideFromHome: Bool
    }

    /// Uploads a FIT file and waits (up to about a minute) for Strava to turn it into an activity.
    /// Returns the activity id, or the upload id when Strava is still working on it.
    func upload(fit: Data, externalId: String, details: Details) async throws -> (activityId: Int?, uploadId: String) {
        var fields: [String: String] = [
            "data_type": "fit",
            "external_id": externalId,
            "name": details.name,
            "description": details.description,
            "sport_type": details.sportType,
        ]
        if details.trainer { fields["trainer"] = "1" }
        if details.commute { fields["commute"] = "1" }
        let boundary = "hub-\(UUID().uuidString)"
        var request = try await authorized("uploads", method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.multipart(fields, file: fit, filename: "\(externalId).fit", boundary: boundary)
        request.timeoutInterval = 120
        var upload: Upload = try await send(request)
        guard let id = upload.id_str else { throw Failure.strava(upload.error ?? "Strava didn't accept the file.") }
        // Strava asks for at most one poll a second; most files are ready in about two.
        for attempt in 0..<30 {
            if let error = upload.error { throw Failure.strava(Self.clean(error)) }
            if let activity = upload.activity_id { return (activity, id) }
            try await Task.sleep(for: .seconds(attempt < 5 ? 1.5 : 3))
            upload = try await send(try await authorized("uploads/\(id)"))
        }
        return (nil, id)
    }

    /// Where an upload has got to: its activity id once Strava has made one.
    func uploadStatus(_ uploadId: String) async throws -> Upload {
        try await send(try await authorized("uploads/\(uploadId)"))
    }

    /// A manual activity, for a workout the watch didn't record.
    func createActivity(details: Details, start: Date, elapsedSeconds: Int, distanceMeters: Double?) async throws -> Int {
        var fields: [String: String] = [
            "name": details.name,
            "description": details.description,
            "sport_type": details.sportType,
            "start_date_local": Self.localISO(start),
            "elapsed_time": String(max(1, elapsedSeconds)),
        ]
        if let distanceMeters, distanceMeters > 0 { fields["distance"] = String(format: "%.1f", distanceMeters) }
        if details.trainer { fields["trainer"] = "1" }
        if details.commute { fields["commute"] = "1" }
        var request = try await authorized("activities", method: "POST")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(fields)
        let activity: Activity = try await send(request)
        return activity.id
    }

    /// Name, description, sport and flags on an activity already on Strava.
    func update(activityId: Int, details: Details) async throws {
        struct Body: Encodable {
            var name: String
            var description: String
            var sport_type: String
            var trainer: Bool
            var commute: Bool
            var hide_from_home: Bool
        }
        var request = try await authorized("activities/\(activityId)", method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(name: details.name, description: details.description, sport_type: details.sportType,
                                                         trainer: details.trainer, commute: details.commute, hide_from_home: details.hideFromHome))
        let _: Activity = try await send(request)
    }

    static func activityURL(_ id: Int) -> URL { URL(string: "https://www.strava.com/activities/\(id)")! }

    // MARK: Requests

    private func authorized(_ path: String, method: String = "GET") async throws -> URLRequest {
        var request = URLRequest(url: Self.api.appending(path: path))
        request.httpMethod = method
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            return try JSONDecoder().decode(T.self, from: data)
        case 401:
            throw Failure.strava("Strava turned the request down. Connect Strava again in Account › Strava.")
        case 429:
            throw Failure.strava("Strava's rate limit is used up for now. Try again in 15 minutes.")
        default:
            // An upload error comes back as an Upload with its reason in `error`.
            if let upload = try? JSONDecoder().decode(Upload.self, from: data), let error = upload.error {
                throw Failure.strava(Self.clean(error))
            }
            throw Failure.strava(Self.message(data) ?? "Strava answered \(status).")
        }
    }

    // MARK: Sign-in sheet

    private var context: PresentationContext?

    private func authenticate(_ url: URL) async throws -> URL {
        defer { context = nil }
        return try await withCheckedThrowingContinuation { continuation in
            let sheet = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.callbackScheme) { callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: Failure.cancelled)
                } else {
                    continuation.resume(throwing: error ?? Failure.cancelled)
                }
            }
            let context = PresentationContext()
            self.context = context
            sheet.presentationContextProvider = context
            sheet.start()
        }
    }

    private final class PresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }

    // MARK: Encoding

    private static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
    }

    private static func multipart(_ fields: [String: String], file: Data, filename: String, boundary: String) -> Data {
        var body = Data()
        for (key, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(file)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// Local wall-clock time with its offset, as Strava's start_date_local wants it.
    private static func localISO(_ date: Date) -> String {
        let format = ISO8601DateFormatter()
        format.timeZone = .current
        format.formatOptions = [.withInternetDateTime]
        return format.string(from: date)
    }

    /// Strava's upload errors can carry HTML ("<a href=…>"); keep the words.
    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    private static func message(_ data: Data) -> String? {
        struct Fault: Decodable { var message: String?; var errors: [Item]?; struct Item: Decodable { var field: String?; var code: String? } }
        guard let fault = try? JSONDecoder().decode(Fault.self, from: data) else { return nil }
        // Since mid-2026 Strava switches off API apps whose owner has no paid subscription.
        if fault.errors?.contains(where: { $0.field == "Status" && $0.code == "Inactive" }) == true {
            return "Strava has switched this API app off: it needs a paid Strava subscription on your account. Subscribe, then post again."
        }
        let detail = fault.errors?.compactMap { e in [e.field, e.code].compactMap { $0 }.joined(separator: " ") }.joined(separator: ", ")
        return [fault.message, detail].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ": ")
    }

    // MARK: Keychain

    private static func load<T: Decodable>(_ key: String) -> T? {
        Keychain.read(key).flatMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) }
    }

    private static func store(_ value: some Encodable, _ key: String) {
        guard let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8) else { return }
        Keychain.write(text, for: key)
    }
}
