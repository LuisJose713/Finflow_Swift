import Foundation

enum APIError: LocalizedError {
    case invalidURL, invalidResponse, server(String), unauthorized, decoding
    var errorDescription: String? {
        switch self {
        case .invalidURL: return "La dirección del servidor no es válida."
        case .invalidResponse: return "El servidor devolvió una respuesta no válida."
        case .server(let message): return message
        case .unauthorized: return "Tu sesión venció. Inicia sesión nuevamente."
        case .decoding: return "No pudimos interpretar la respuesta del servidor."
        }
    }
}

final class APIClient: @unchecked Sendable {
    static let shared = APIClient()
    private let session: URLSession
    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 60
        #if DEBUG
        if ProcessInfo.processInfo.environment["FINFLOW_UI_TESTING"] == "1" {
            config.protocolClasses = [PreviewAPIProtocol.self]
        }
        #endif
        session = URLSession(configuration: config)
    }
    init(session: URLSession) { self.session = session }
    // Fixed HTTPS API origin; arbitrary hosts must never receive bearer credentials.
    let baseURL = "https://finflow-backend-production.up.railway.app"

    private let publicAuthPaths: Set<String> = [
        "/auth/login", "/auth/register", "/auth/refresh", "/auth/logout", "/auth/google/login", "/auth/google/register"
    ]

    func apiURL(_ path: String, query: [String: String] = [:]) throws -> URL {
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              var components = URLComponents(string: baseURL + path) else { throw APIError.invalidURL }
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = components.url, sameHTTPSOrigin(url, as: URL(string: baseURL)) else { throw APIError.invalidURL }
        return url
    }

    func request<T: Decodable>(_ path: String, method: String = "GET", body: Encodable? = nil, query: [String: String] = [:], responseType: T.Type = T.self) async throws -> T {
        var request = try URLRequest(url: apiURL(path, query: query))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyHeaders(to: &request, hasJSONBody: body != nil)
        if let body { request.httpBody = try JSONEncoder().encode(AnyEncodable(body)) }
        let (data, http) = try await sendWithRenewal(request)
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 {
                invalidateOnlyTokenUsed(by: request)
                throw APIError.unauthorized
            }
            let serverMessage = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (serverMessage?["message"] as? String) ?? (serverMessage?["error"] as? String)
            throw APIError.server(message.map { String($0.prefix(280)) } ?? "Error HTTP \(http.statusCode)")
        }
        do {
            let decoded = try JSONDecoder().decode(T.self, from: data)
            notifyFinancialChange(path: path, method: method)
            return decoded
        }
        catch { throw APIError.decoding }
    }

    func perform(_ path: String, method: String = "GET", body: Encodable? = nil) async throws {
        var request = try URLRequest(url: apiURL(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyHeaders(to: &request, hasJSONBody: body != nil)
        if let body { request.httpBody = try JSONEncoder().encode(AnyEncodable(body)) }
        let (data, http) = try await sendWithRenewal(request)
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 {
                // A delayed response must never revoke a newer Keychain session.
                invalidateOnlyTokenUsed(by: request)
                throw APIError.unauthorized
            }
            let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (payload?["message"] as? String) ?? (payload?["error"] as? String)
            throw APIError.server(message.map { String($0.prefix(280)) } ?? "Error HTTP \(http.statusCode)")
        }
        notifyFinancialChange(path: path, method: method)
    }

    private func notifyFinancialChange(path: String, method: String) {
        guard method != "GET", ["/transactions", "/accounts", "/goals", "/planned-expenses", "/recurring", "/budgets", "/categories"].contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return }
        NotificationCenter.default.post(name: .finflowFinanceChanged, object: nil)
    }

    private func sendWithRenewal(_ request: URLRequest, limit: Int = HTTPBodyLimit.json) async throws -> (Data, HTTPURLResponse) {
        let result = try await session.boundedData(for: request, limit: limit)
        guard result.1.statusCode == 401, !publicAuthPaths.contains(request.url?.path ?? "") else { return result }
        let sentToken = request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
        // Only session restoration can recover with a refresh token and no bearer.
        guard sentToken != nil || (request.url?.path == "/auth/me" && request.httpMethod == "GET") else { return result }
        do {
            if let renewed = try await SessionRenewal.shared.renew(failedToken: sentToken) {
                try Task.checkCancellation()
                var replay = request
                replay.setValue("Bearer " + renewed, forHTTPHeaderField: "Authorization")
                let renewedResult = try await session.boundedData(for: replay, limit: limit)
                if renewedResult.1.statusCode == 401 {
                    invalidateOnlyTokenUsed(by: replay)
                    throw APIError.unauthorized
                }
                return renewedResult
            }
        } catch APIError.unauthorized {
            invalidateOnlyTokenUsed(by: request)
            throw APIError.unauthorized
        }
        return result
    }

    /// Only the exact token that received a 401 may be removed. A response
    /// from an older request must never terminate a newer login on this device.
    private func invalidateOnlyTokenUsed(by request: URLRequest) {
        guard let header = request.value(forHTTPHeaderField: "Authorization"),
              header.hasPrefix("Bearer ") else { return }
        let sentToken = String(header.dropFirst("Bearer ".count))
        TokenStore.shared.deleteSession(ifTokenMatches: sentToken)
    }

    /// The backend resolves ownership exclusively from the verified bearer JWT.
    private func applyHeaders(to request: inout URLRequest, hasJSONBody: Bool) {
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ios", forHTTPHeaderField: "X-Client-Type")
        if hasJSONBody { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        // Public login/registration must not carry a stale bearer token.
        // A previous authenticated session must not be revoked by a failed login.
        guard !publicAuthPaths.contains(request.url?.path ?? "") else { return }
        if let token = TokenStore.shared.read("token"), !token.isEmpty {
            request.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
    }

    func download(_ path: String, query: [String: String] = [:]) async throws -> Data {
        var request = try URLRequest(url: apiURL(path, query: query))
        applyHeaders(to: &request, hasJSONBody: false)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, http) = try await sendWithRenewal(request, limit: HTTPBodyLimit.report)
        if http.statusCode == 401 {
            invalidateOnlyTokenUsed(by: request)
            throw APIError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else { throw APIError.server("No fue posible exportar el archivo.") }
        return data
    }
}

extension Notification.Name {
    static let finflowFinanceChanged = Notification.Name("finflow.financeChanged")
}

/// Background polling yields to an existing read. Explicit reloads supersede
/// older snapshots, so a response started before a save cannot undo that save.
struct FinanceRefreshState {
    private var current: UUID?

    mutating func begin(silent: Bool) -> UUID? {
        if silent && current != nil { return nil }
        let request = UUID()
        current = request
        return request
    }

    func accepts(_ request: UUID) -> Bool { current == request }

    @discardableResult
    mutating func finish(_ request: UUID) -> Bool {
        guard accepts(request) else { return false }
        current = nil
        return true
    }

    mutating func invalidate() { current = nil }
}

private struct AnyEncodable: Encodable {
    private let encodeValue: (Encoder) throws -> Void
    init(_ value: Encodable) { encodeValue = value.encode }
    func encode(to encoder: Encoder) throws { try encodeValue(encoder) }
}

/// Requests made with the same token share one renewal. Each retry receives that exact replacement.
actor SessionRenewal {
    static let shared = SessionRenewal()
    private let session: URLSession
    private var pending: [String?: Task<String?, Error>] = [:]

    init(session: URLSession? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        config.httpShouldSetCookies = false
        config.urlCache = nil
        self.session = session ?? URLSession(configuration: config)
    }

    func renew(failedToken: String?) async throws -> String? {
        let (current, refresh) = TokenStore.shared.renewalCredentials()
        if current != failedToken { return sameOwner(current, failedToken) ? current : nil }
        if let work = pending[failedToken] { return try await work.value }
        let work = Task<String?, Error> {
            guard current != nil || refresh != nil else { return nil }
            let path = refresh == nil ? "/auth/session" : "/auth/refresh"
            var request = try URLRequest(url: APIClient.shared.apiURL(path))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let refresh { request.httpBody = try JSONEncoder().encode(["refreshToken": refresh]) }
            else {
                if let current { request.setValue("Bearer " + current, forHTTPHeaderField: "Authorization") }
                request.httpBody = Data("{}".utf8)
            }
            let (data, http) = try await session.boundedData(for: request, limit: HTTPBodyLimit.small)
            if http.statusCode == 401 || http.statusCode == 403 { throw APIError.unauthorized }
            guard (200..<300).contains(http.statusCode) else { throw APIError.server("No pudimos renovar la sesión. Revisa tu conexión.") }
            let tokens = try JSONDecoder().decode(AuthResponse.self, from: data)
            return TokenStore.shared.replaceCredentials(tokens, ifTokenMatches: current) ? tokens.token : nil
        }
        pending[failedToken] = work
        defer { pending.removeValue(forKey: failedToken) }
        return try await work.value
    }

    private func sameOwner(_ first: String?, _ second: String?) -> Bool {
        func subject(_ token: String?) -> String? {
            guard let encoded = token?.split(separator: ".").dropFirst().first else { return nil }
            var base = String(encoded).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base += String(repeating: "=", count: (4 - base.count % 4) % 4)
            guard let data = Data(base64Encoded: base),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return object["sub"] as? String
        }
        guard let firstSubject = subject(first), let secondSubject = subject(second) else { return false }
        return !firstSubject.isEmpty && firstSubject == secondSubject
    }
}
