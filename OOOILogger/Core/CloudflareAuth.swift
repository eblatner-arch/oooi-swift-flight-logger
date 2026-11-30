import AuthenticationServices
import Foundation
import Security
import UIKit

/// Minimal Keychain wrapper for storing the Cloudflare Access session token (CF_Authorization).
enum KeychainStore {
    private static let service = "com.ericsflights.oooilogger"

    static func load(_ account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else { return "" }
        return str
    }

    static func save(_ value: String, account: String) {
        if value.isEmpty {
            delete(account)
            return
        }
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct CloudflareAuthResult {
    let token: String
    let email: String?
    let directOK: Bool
}

enum CloudflareAuthError: LocalizedError {
    case cancelled
    case invalidCallback
    case stateMismatch
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Sign-in cancelled."
        case .invalidCallback: return "Could not read the sign-in response from the add-on."
        case .stateMismatch: return "Sign-in check failed. Please try again."
        case .failed(let msg): return msg
        }
    }
}

@MainActor
private final class PresentationAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive {
            if let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
                return win
            }
        }
        if let win = scenes.first?.windows.first {
            return win
        }
        return ASPresentationAnchor()
    }
}

/// Runs Cloudflare Access sign-in (Email OTP or Google SSO) in a system Safari sheet
/// (ASWebAuthenticationSession), which Google SSO permits and shares Safari cookies/passkeys with.
/// After Cloudflare Access authenticates the user, the add-on's /api/auth/app-callback redirects
/// back to oooi://auth#cf_token=... so the app can send CF_Authorization on API requests.
@MainActor
final class CloudflareAuth {
    static let shared = CloudflareAuth()
    private var activeSession: ASWebAuthenticationSession?
    private let anchor = PresentationAnchor()

    private init() {}

    func signIn(baseURL: URL, ephemeral: Bool = false) async throws -> CloudflareAuthResult {
        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let cbURL = baseURL.appendingPathComponent("api/auth/app-callback")
        var comps = URLComponents(url: cbURL, resolvingAgainstBaseURL: true)
        comps?.queryItems = [URLQueryItem(name: "state", value: state)]
        guard let authURL = comps?.url else {
            throw CloudflareAuthError.failed("Invalid server address.")
        }

        let callbackURL: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: "oooi") { url, err in
                Task { @MainActor in
                    self.activeSession = nil
                    if let err {
                        if let authErr = err as? ASWebAuthenticationSessionError,
                           authErr.code == .canceledLogin {
                            cont.resume(throwing: CloudflareAuthError.cancelled)
                        } else {
                            cont.resume(throwing: CloudflareAuthError.failed(err.localizedDescription))
                        }
                        return
                    }
                    guard let url else {
                        cont.resume(throwing: CloudflareAuthError.invalidCallback)
                        return
                    }
                    cont.resume(returning: url)
                }
            }
            session.presentationContextProvider = self.anchor
            session.prefersEphemeralWebBrowserSession = ephemeral
            self.activeSession = session
            if !session.start() {
                self.activeSession = nil
                cont.resume(throwing: CloudflareAuthError.failed("Could not open the sign-in sheet."))
            }
        }

        let params = Self.parseParams(callbackURL)
        if let gotState = params["state"], !gotState.isEmpty, gotState != state {
            throw CloudflareAuthError.stateMismatch
        }
        let token = params["cf_token"] ?? ""
        let email = params["email"]
        let directOK = params["ok"] == "1"
        if token.isEmpty && !directOK {
            throw CloudflareAuthError.invalidCallback
        }
        return CloudflareAuthResult(token: token, email: email, directOK: directOK)
    }

    private static func parseParams(_ url: URL) -> [String: String] {
        var out: [String: String] = [:]
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return out }
        if let items = comps.queryItems {
            for item in items { out[item.name] = item.value ?? "" }
        }
        if let frag = comps.fragment, !frag.isEmpty,
           let fComps = URLComponents(string: "https://x.invalid?" + frag),
           let items = fComps.queryItems {
            for item in items { out[item.name] = item.value ?? "" }
        }
        return out
    }

    /// Reads the payload of a Cloudflare Access JWT (display-only, no signature verification).
    nonisolated static func jwtPayload(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    nonisolated static func jwtEmail(_ jwt: String) -> String? {
        jwtPayload(jwt)?["email"] as? String
    }

    nonisolated static func jwtExpiry(_ jwt: String) -> Date? {
        guard let exp = jwtPayload(jwt)?["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
