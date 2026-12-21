import Foundation
import Security

/// The notch's line to the house hub on the Pi. Like the iPhone and the wall iPad, the Mac makes
/// its own long random device key, pairs it once at /api/mobile/login and sends it as a bearer
/// token. The hub is tailnet-only, so reaching it is what lets the Mac pair.
final class HubClient: @unchecked Sendable {
    static let shared = HubClient()

    /// The hub on the Pi, served on the tailnet. Change it from the notch's settings.
    static let defaultURL = "https://armstrong-raspberry-pi.tail677e2a.ts.net:9443"
    private static let urlKey = "notch.hubURL"

    private let lock = NSLock()
    private var paired = false

    var baseURL: URL {
        let raw = UserDefaults.standard.string(forKey: Self.urlKey) ?? Self.defaultURL
        return URL(string: raw) ?? URL(string: Self.defaultURL)!
    }

    func setBaseURL(_ raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty, !value.contains("://") { value = "https://" + value }
        while value.hasSuffix("/") { value.removeLast() }
        UserDefaults.standard.set(value.isEmpty ? nil : value, forKey: Self.urlKey)
        lock.withLock { paired = false }
    }

    // MARK: Device key

    private var cachedKey: String?

    /// Kept in a file only you can read, made on first use; read once per launch.
    private var deviceKey: String {
        lock.lock(); defer { lock.unlock() }
        if let cachedKey { return cachedKey }
        var key = KeyFile.read()
        if key == nil {
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            key = bytes.map { String(format: "%02x", $0) }.joined()
            KeyFile.write(key!)
        }
        cachedKey = key
        return key!
    }

    /// Pairs the key once per launch (a repeat is fine on the hub's side).
    func pairIfNeeded() async throws {
        let done = lock.withLock { paired }
        if done { return }
        let host = Host.current().localizedName ?? "Mac"
        let (data, http) = try await raw("/api/mobile/login", method: "POST", body: ["key": deviceKey, "device": "\(host) notch"], auth: false)
        guard http.statusCode == 200 else { throw HubError.from(data, status: http.statusCode) }
        lock.withLock { paired = true }
    }

    // MARK: Requests

    func get(_ path: String, timeout: TimeInterval = 15) async throws -> [String: Any] {
        try await call(path, method: "GET", body: nil, timeout: timeout)
    }

    func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 60) async throws -> [String: Any] {
        try await call(path, method: "POST", body: body, timeout: timeout)
    }

    func delete(_ path: String) async throws { _ = try await call(path, method: "DELETE", body: nil, timeout: 15) }

    private func call(_ path: String, method: String, body: [String: Any]?, timeout: TimeInterval) async throws -> [String: Any] {
        try await pairIfNeeded()
        var (data, http) = try await raw(path, method: method, body: body, timeout: timeout)
        if http.statusCode == 401 {
            // The hub forgot this Mac (devices.json reset): pair again and retry once.
            lock.withLock { paired = false }
            try await pairIfNeeded()
            (data, http) = try await raw(path, method: method, body: body, timeout: timeout)
        }
        guard (200..<300).contains(http.statusCode) else { throw HubError.from(data, status: http.statusCode) }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// A request carrying the device key, for callers that read the body as a stream.
    func request(_ path: String, method: String = "POST", body: [String: Any]? = nil, timeout: TimeInterval = 120) throws -> URLRequest {
        var req = URLRequest(url: URL(string: path, relativeTo: baseURL)!.absoluteURL, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(deviceKey)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func raw(_ path: String, method: String, body: [String: Any]?, auth: Bool = true, timeout: TimeInterval = 15) async throws -> (Data, HTTPURLResponse) {
        var req = try request(path, method: method, body: body, timeout: timeout)
        if !auth { req.setValue(nil, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

struct HubError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func from(_ data: Data, status: Int) -> HubError {
        let said = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        return HubError(message: said ?? "The hub answered \(status).")
    }
}

/// The device key, in Application Support with owner-only permissions. Not the Keychain: this
/// app is ad-hoc signed, so every rebuild looks like a new app to it and asks for the password.
private enum KeyFile {
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Armstrong Hub", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("notch-device-key")
    }

    static func read() -> String? {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.count >= 32 ? key : nil
    }

    static func write(_ key: String) {
        FileManager.default.createFile(atPath: url.path, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600])
    }
}
