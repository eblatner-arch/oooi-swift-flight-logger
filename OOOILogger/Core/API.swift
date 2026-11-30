import Foundation

struct APIError: LocalizedError {
    let message: String
    let status: Int          // 0 = could not reach Home Assistant
    let needsCloudflareAuth: Bool

    init(message: String, status: Int, needsCloudflareAuth: Bool = false) {
        self.message = message
        self.status = status
        self.needsCloudflareAuth = needsCloudflareAuth
    }

    var errorDescription: String? { message }
    var offline: Bool { status == 0 && !needsCloudflareAuth }
    static let unreachable = APIError(message: "Cannot reach Home Assistant. Check your connection.", status: 0)
    static let cloudflareLoginRequired = APIError(message: "Cloudflare Access requires sign-in.", status: 401, needsCloudflareAuth: true)
}

/// Prevents URLSession from silently following Cloudflare Access login redirects into an HTML page.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if API.isCloudflareURL(request.url) {
            completionHandler(nil)
        } else {
            completionHandler(request)
        }
    }
}

/// Talks to the add-on's direct port (for example https://oooi.eblatner.com through Cloudflare Access,
/// or http://homeassistant:8199 over Tailscale / LAN).
final class API {
    static let shared = API()
    private let session: URLSession
    private let redirectGuard = RedirectGuard()

    private init() {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 180
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.waitsForConnectivity = false
        session = URLSession(configuration: c, delegate: redirectGuard, delegateQueue: nil)
    }

    var baseString: String {
        get { UserDefaults.standard.string(forKey: "serverURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "serverURL") }
    }
    /// The add-on's oooi_auth cookie, kept after logging in with app_password.
    var token: String {
        get { UserDefaults.standard.string(forKey: "authToken") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "authToken") }
    }
    /// The Cloudflare Access CF_Authorization JWT, stored in Keychain.
    var cfToken: String {
        get { KeychainStore.load("cf_authorization") }
        set { KeychainStore.save(newValue, account: "cf_authorization") }
    }
    /// Optional email from Cloudflare Access sign-in (display-only).
    var cfEmail: String {
        get {
            let saved = UserDefaults.standard.string(forKey: "cfEmail") ?? ""
            if !saved.isEmpty { return saved }
            return CloudflareAuth.jwtEmail(cfToken) ?? ""
        }
        set { UserDefaults.standard.set(newValue, forKey: "cfEmail") }
    }

    private var cookieHeader: String? {
        var parts: [String] = []
        if !cfToken.isEmpty { parts.append("CF_Authorization=\(cfToken)") }
        if !token.isEmpty { parts.append("oooi_auth=\(token)") }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    static func normalize(_ s: String) -> String {
        var v = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return "" }
        let low = v.lowercased()
        if !low.hasPrefix("http://") && !low.hasPrefix("https://") {
            let hostPart = low.split(separator: "/").first.map(String.init) ?? low
            let isIPv4 = hostPart.split(separator: ".").count == 4 && hostPart.allSatisfy { $0.isNumber || $0 == "." }
            let isLocal = hostPart.contains(":") || !hostPart.contains(".") || isIPv4
                || hostPart.hasSuffix(".local") || hostPart.hasSuffix(".lan")
            v = (isLocal ? "http://" : "https://") + v
        }
        while v.hasSuffix("/") { v.removeLast() }
        return v
    }
    var base: URL? { baseString.isEmpty ? nil : URL(string: baseString + "/") }
    var configured: Bool { base != nil }
    var usesHTTPS: Bool { baseString.lowercased().hasPrefix("https://") }

    func url(_ path: String) -> URL? { base.flatMap { URL(string: path, relativeTo: $0)?.absoluteURL } }

    static func isCloudflareURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        let host = (url.host ?? "").lowercased()
        if host == "cloudflareaccess.com" || host.hasSuffix(".cloudflareaccess.com") { return true }
        if url.path.lowercased().hasPrefix("/cdn-cgi/access/") { return true }
        return false
    }

    static func isCloudflareChallenge(_ http: HTTPURLResponse) -> Bool {
        if (300..<400).contains(http.statusCode), let loc = http.value(forHTTPHeaderField: "Location") {
            let low = loc.lowercased()
            if low.contains("cloudflareaccess.com") || low.contains("/cdn-cgi/access/") { return true }
            if isCloudflareURL(URL(string: loc)) { return true }
        }
        if isCloudflareURL(http.url) { return true }
        if http.statusCode == 403 && http.value(forHTTPHeaderField: "CF-Ray") != nil {
            let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if ct.contains("text/html") { return true }
        }
        return false
    }

    func raw(_ method: String, _ path: String, body: Data? = nil, contentType: String? = nil,
             headers: [String: String] = [:], timeout: TimeInterval = 15, metrics: MetricsCatcher? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let u = url(path) else { throw APIError(message: "Add your Home Assistant address in Settings.", status: 0) }
        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.httpMethod = method
        req.httpBody = body
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let cookie = cookieHeader { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: req, delegate: metrics) } catch { throw APIError.unreachable }
        guard let http = resp as? HTTPURLResponse else { throw APIError.unreachable }
        if Self.isCloudflareChallenge(http) { throw APIError.cloudflareLoginRequired }
        return (data, http)
    }

    /// JSON request; throws the add-on's own error text on failure.
    @discardableResult
    func call(_ method: String, _ path: String, json: Any? = nil, body: Data? = nil, contentType: String? = nil,
              headers: [String: String] = [:], timeout: TimeInterval = 15, metrics: MetricsCatcher? = nil) async throws -> JSON {
        var b = body, ct = contentType
        if let json { b = try JSONSerialization.data(withJSONObject: json); ct = "application/json" }
        let (data, http) = try await raw(method, path, body: b, contentType: ct, headers: headers, timeout: timeout, metrics: metrics)
        let j = (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:]
        if http.statusCode == 401 { throw APIError(message: (j["error"] as? String) ?? "Log in again.", status: 401) }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError(message: (j["error"] as? String) ?? "Request failed (\(http.statusCode))", status: http.statusCode)
        }
        return j
    }

    /// The add-on's change stream (server-sent events): a line per change and a ping every 15 s.
    func events() async throws -> URLSession.AsyncBytes {
        guard let u = url("api/events") else { throw APIError.unreachable }
        var req = URLRequest(url: u, timeoutInterval: 45)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let cookie = cookieHeader { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (bytes, resp) = try await session.bytes(for: req)
        guard let http = resp as? HTTPURLResponse else { throw APIError.unreachable }
        if Self.isCloudflareChallenge(http) { throw APIError.cloudflareLoginRequired }
        if http.statusCode == 401 { throw APIError(message: "Log in again.", status: 401) }
        guard http.statusCode == 200 else { throw APIError(message: "No live stream", status: http.statusCode) }
        return bytes
    }

    /// POST api/login and keep the cookie it sets.
    func login(password: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["password": password])
        let (data, http) = try await raw("POST", "api/login", body: body, contentType: "application/json")
        if http.statusCode != 200 {
            let j = (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:]
            throw APIError(message: (j["error"] as? String) ?? "Login failed (\(http.statusCode))", status: http.statusCode)
        }
        if let sc = http.value(forHTTPHeaderField: "Set-Cookie"),
           let r = sc.range(of: "oooi_auth=") {
            token = String(sc[r.upperBound...].prefix { $0 != ";" && $0 != "," })
        } else {
            token = ""   // no app_password on the add-on
        }
    }
}

/// Collects URLSession timing for one request (used by the scan timer) and guards Cloudflare redirects.
final class MetricsCatcher: NSObject, URLSessionTaskDelegate {
    private(set) var transaction: URLSessionTaskTransactionMetrics?
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        transaction = metrics.transactionMetrics.last
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if API.isCloudflareURL(request.url) {
            completionHandler(nil)
        } else {
            completionHandler(request)
        }
    }
    /// Seconds spent sending the photo (connect + upload) and waiting for the add-on's answer (Gemini).
    var split: (upload: Double, server: Double)? {
        guard let t = transaction, let start = t.fetchStartDate, let sent = t.requestEndDate, let first = t.responseStartDate else { return nil }
        return (sent.timeIntervalSince(start), first.timeIntervalSince(sent))
    }
}
