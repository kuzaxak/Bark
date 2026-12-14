// Licensed under GPL-3.0. See LICENSE.

import AppKit
import CryptoKit
import Foundation
import Network
import Security

enum GoogleCalendarError: Error, Equatable {
    case unavailable, authorization, revoked, cancelled, identity, permission, conflict
    case notFound, gone, syncTokenInvalid, invalidResponse
}

struct GoogleCalendarClient: Sendable {
    let id: String
    let secret: String?

    static func bundled() -> Self? {
        let environment = ProcessInfo.processInfo.environment
        guard let id = (Bundle.main.object(forInfoDictionaryKey: "BarkGoogleCalendarClientID") as? String)
                ?? environment["BARK_GOOGLE_CALENDAR_CLIENT_ID"],
              id.hasSuffix(".apps.googleusercontent.com") else { return nil }
        return Self(id: id, secret: (Bundle.main.object(forInfoDictionaryKey: "BarkGoogleCalendarClientSecret") as? String)
                    ?? environment["BARK_GOOGLE_CALENDAR_CLIENT_SECRET"])
    }
}

struct GoogleCalendarCredential: Codable, Equatable, Sendable {
    let subject: String
    let email: String?
    let canRespond: Bool
    let refreshToken: String
    // Older entries have no revision and stay readable until the next authorization.
    let revision: UUID?

    init(subject: String, email: String?, canRespond: Bool, refreshToken: String) {
        self.subject = subject
        self.email = email
        self.canRespond = canRespond
        self.refreshToken = refreshToken
        revision = UUID()
    }
}

struct GoogleCalendarToken: Decodable, Sendable {
    let accessToken: String
    let expiresIn: Int
    let refreshToken: String?
    let idToken: String?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", expiresIn = "expires_in", refreshToken = "refresh_token"
        case idToken = "id_token", scope
    }
}

enum GoogleCalendarTransport {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 35
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func send(_ request: URLRequest) async throws -> Data {
        guard let url = request.url, url.scheme == "https",
              ["www.googleapis.com", "oauth2.googleapis.com"].contains(url.host ?? ""),
              url.user == nil, url.password == nil, url.port == nil else { throw GoogleCalendarError.invalidResponse }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GoogleCalendarError.invalidResponse }
        return try responseData(data, status: http.statusCode, host: url.host)
    }

    static func responseData(_ data: Data, status: Int, host: String?) throws -> Data {
        switch status {
        case 200...299: return data
        case 400 where host == "oauth2.googleapis.com":
            let error = try? JSONDecoder().decode(TokenError.self, from: data)
            if error?.error == "invalid_grant" { throw GoogleCalendarError.revoked }
            throw GoogleCalendarError.unavailable
        case 401: throw GoogleCalendarError.authorization
        case 403:
            let body = try? JSONDecoder().decode(APIError.self, from: data)
            if body?.error.errors?.contains(where: { ["rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded"].contains($0.reason) }) == true {
                throw GoogleCalendarError.unavailable
            }
            throw GoogleCalendarError.permission
        case 404: throw GoogleCalendarError.notFound
        case 410:
            let body = try? JSONDecoder().decode(APIError.self, from: data)
            if body?.error.errors?.contains(where: { $0.reason == "fullSyncRequired" }) == true {
                throw GoogleCalendarError.syncTokenInvalid
            }
            throw GoogleCalendarError.gone
        case 409, 412: throw GoogleCalendarError.conflict
        default: throw GoogleCalendarError.unavailable
        }
    }

    private struct TokenError: Decodable { let error: String }
    private struct APIError: Decodable {
        struct Body: Decodable {
            struct Reason: Decodable { let reason: String }
            let errors: [Reason]?
        }
        let error: Body
    }

    static func form(_ fields: [String: String], endpoint: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/" + endpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.sorted(by: { $0.key < $1.key }).map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
        }.joined(separator: "&").utf8)
        return try await send(request)
    }
}

enum GoogleCalendarKeychain {
    private static let lock = NSLock()

    private static func query(_ subject: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "ee.qdo.nook") + ".live-calendar.google",
         kSecAttrAccount as String: subject]
    }

    static func read(_ subject: String) throws -> GoogleCalendarCredential {
        var query = query(subject)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            throw status == errSecItemNotFound ? GoogleCalendarError.authorization : GoogleCalendarError.unavailable
        }
        let credential = try JSONDecoder().decode(GoogleCalendarCredential.self, from: data)
        guard credential.subject == subject else { throw GoogleCalendarError.identity }
        return credential
    }

    static func save(_ credential: GoogleCalendarCredential) throws {
        try lock.withLock {
            let key = query(credential.subject)
            let data = try JSONEncoder().encode(credential)
            let update = [kSecValueData as String: data]
            let status = SecItemUpdate(key as CFDictionary, update as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound,
                  SecItemAdd(key.merging(update) { _, value in value } as CFDictionary, nil) == errSecSuccess else {
                throw GoogleCalendarError.unavailable
            }
        }
    }

    static func remove(_ subject: String) throws {
        try lock.withLock { try delete(subject) }
    }

    static func removeIfCurrent(_ credential: GoogleCalendarCredential) throws {
        try lock.withLock {
            guard let saved = try? read(credential.subject), saved == credential else { return }
            try delete(credential.subject)
        }
    }

    private static func delete(_ subject: String) throws {
        let status = SecItemDelete(query(subject) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GoogleCalendarError.unavailable }
    }
}

enum GoogleCalendarOAuth {
    static let listScope = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
    static let readScope = "https://www.googleapis.com/auth/calendar.events.readonly"
    static let writeScope = "https://www.googleapis.com/auth/calendar.events"

    @MainActor
    static func connect(client: GoogleCalendarClient, allowRSVP: Bool,
                        existingSubject: String?) async throws -> (GoogleCalendarCredential, GoogleCalendarToken) {
        let state = try random()
        let nonce = try random()
        let verifier = try random()
        let callback = try GoogleCalendarLoopback(state: state)
        let scopes = ["openid", listScope, allowRSVP ? writeScope : readScope] + (allowRSVP ? ["email"] : [])
        let (code, redirect) = try await callback.code { redirect in
            var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            url.queryItems = [
                .init(name: "client_id", value: client.id), .init(name: "redirect_uri", value: redirect),
                .init(name: "response_type", value: "code"), .init(name: "scope", value: scopes.joined(separator: " ")),
                .init(name: "access_type", value: "offline"), .init(name: "prompt", value: "select_account consent"),
                .init(name: "state", value: state), .init(name: "nonce", value: nonce),
                .init(name: "code_challenge", value: Data(SHA256.hash(data: Data(verifier.utf8))).googleBase64URL),
                .init(name: "code_challenge_method", value: "S256")
            ]
            return url.url.map { NSWorkspace.shared.open($0) } ?? false
        }
        return try await exchange(client: client, code: code, redirect: redirect, verifier: verifier,
                                  nonce: nonce, allowRSVP: allowRSVP, existingSubject: existingSubject)
    }

    private static func exchange(client: GoogleCalendarClient, code: String, redirect: String, verifier: String,
                                 nonce: String, allowRSVP: Bool, existingSubject: String?) async throws
    -> (GoogleCalendarCredential, GoogleCalendarToken) {
        let token = try await requestToken(client, fields: [
            "code": code, "redirect_uri": redirect, "code_verifier": verifier, "grant_type": "authorization_code"
        ])
        guard let jwt = token.idToken, let refresh = token.refreshToken, !refresh.isEmpty else {
            throw GoogleCalendarError.authorization
        }
        let claims = try await verify(jwt, client: client, nonce: nonce)
        guard existingSubject == nil || claims.sub == existingSubject else { throw GoogleCalendarError.identity }
        let granted = Set(token.scope?.split(separator: " ").map(String.init) ?? [])
        guard granted.contains(listScope), granted.contains(readScope) || granted.contains(writeScope),
              !allowRSVP || (granted.contains(writeScope) && claims.emailVerified == true && claims.email?.isEmpty == false)
        else { throw GoogleCalendarError.permission }
        let credential = GoogleCalendarCredential(subject: claims.sub, email: claims.emailVerified == true ? claims.email : nil,
                                                  canRespond: allowRSVP, refreshToken: refresh)
        try Task.checkCancellation()
        try GoogleCalendarKeychain.save(credential)
        return (credential, token)
    }

    static func requestToken(_ client: GoogleCalendarClient, fields: [String: String]) async throws -> GoogleCalendarToken {
        var fields = fields
        fields["client_id"] = client.id
        fields["client_secret"] = client.secret
        let data = try await GoogleCalendarTransport.form(fields, endpoint: "token")
        let token = try JSONDecoder().decode(GoogleCalendarToken.self, from: data)
        guard !token.accessToken.isEmpty, token.expiresIn > 0 else { throw GoogleCalendarError.invalidResponse }
        return token
    }

    private struct Header: Decodable { let alg: String; let kid: String }
    private struct Claims: Decodable {
        let iss: String
        let aud: String
        let exp: TimeInterval
        let nonce: String
        let sub: String
        let email: String?
        let emailVerified: Bool?

        enum CodingKeys: String, CodingKey {
            case iss, aud, exp, nonce, sub, email, emailVerified = "email_verified"
        }
    }
    private struct Keys: Decodable {
        struct Key: Decodable { let kid: String; let kty: String; let alg: String; let n: String; let e: String }
        let keys: [Key]
    }

    private static func verify(_ jwt: String, client: GoogleCalendarClient, nonce: String) async throws -> Claims {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        let decoder = JSONDecoder()
        guard parts.count == 3, let metadata = Data(googleBase64URL: String(parts[0])),
              let payload = Data(googleBase64URL: String(parts[1])),
              let signature = Data(googleBase64URL: String(parts[2])) else { throw GoogleCalendarError.identity }
        let header = try decoder.decode(Header.self, from: metadata)
        let claims = try decoder.decode(Claims.self, from: payload)
        guard header.alg == "RS256", ["accounts.google.com", "https://accounts.google.com"].contains(claims.iss),
              claims.aud == client.id, claims.exp > Date().timeIntervalSince1970, claims.nonce == nonce,
              !claims.sub.isEmpty else { throw GoogleCalendarError.identity }
        let request = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v3/certs")!)
        let keys = try decoder.decode(Keys.self, from: await GoogleCalendarTransport.send(request))
        guard let key = keys.keys.first(where: { $0.kid == header.kid && $0.kty == "RSA" && $0.alg == "RS256" }),
              let modulus = Data(googleBase64URL: key.n), let exponent = Data(googleBase64URL: key.e),
              let publicKey = SecKeyCreateWithData(der(0x30, integer(modulus) + integer(exponent)) as CFData,
                  [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data(parts.prefix(2).joined(separator: ".").utf8) as CFData, signature as CFData, nil)
        else { throw GoogleCalendarError.identity }
        return claims
    }

    private static func integer(_ value: Data) -> Data {
        let unsigned = Data(value.drop(while: { $0 == 0 }))
        let prefix: Data = unsigned.first.map { $0 >= 128 ? Data([0]) : Data() } ?? Data([0])
        return der(0x02, prefix + unsigned)
    }

    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        if body.count < 128 { return Data([tag, UInt8(body.count)]) + body }
        var length = body.count
        var bytes: [UInt8] = []
        while length > 0 { bytes.insert(UInt8(length & 255), at: 0); length >>= 8 }
        return Data([tag, 0x80 | UInt8(bytes.count)] + bytes) + body
    }

    private static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw GoogleCalendarError.unavailable
        }
        return Data(bytes).googleBase64URL
    }
}

private extension Data {
    var googleBase64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(googleBase64URL value: String) {
        let padding = String(repeating: "=", count: (4 - value.count % 4) % 4)
        self.init(base64Encoded: value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + padding)
    }
}

@MainActor
private final class GoogleCalendarLoopback {
    private let listener: NWListener
    private let state: String
    private var completion: CheckedContinuation<(String, String), Error>?
    private var redirect: String?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var timeout: Task<Void, Never>?

    init(state: String) throws {
        self.state = state
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func code(open: @escaping (String) -> Bool) async throws -> (String, String) {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                listener.stateUpdateHandler = { [weak self] value in
                    MainActor.assumeIsolated {
                        guard let self, self.completion != nil else { return }
                        switch value {
                        case .ready:
                            guard let port = self.listener.port?.rawValue else {
                                self.finish(.failure(GoogleCalendarError.unavailable)); return
                            }
                            let redirect = "http://127.0.0.1:\(port)/calendar-oauth"
                            self.redirect = redirect
                            if !open(redirect) { self.finish(.failure(GoogleCalendarError.unavailable)) }
                        case .failed, .cancelled: self.finish(.failure(GoogleCalendarError.unavailable))
                        default: break
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    MainActor.assumeIsolated { self?.accept(connection) }
                }
                listener.start(queue: .main)
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(180))
                    if !Task.isCancelled { self?.finish(.failure(GoogleCalendarError.cancelled)) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard completion != nil, connections.count < 8 else { connection.cancel(); return }
        connections[ObjectIdentifier(connection)] = connection
        connection.start(queue: .main)
        receive(connection, bytes: Data())
    }

    private func receive(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                let bytes = bytes + (data ?? Data())
                if bytes.count <= 8192, bytes.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.handle(connection, bytes: bytes)
                } else if bytes.count < 8192, !done, error == nil {
                    self.receive(connection, bytes: bytes)
                } else { self.close(connection) }
            }
        }
    }

    private func handle(_ connection: NWConnection, bytes: Data) {
        let line = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        let parts = line.split(separator: " ")
        guard let redirect, completion != nil, parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/calendar-oauth?"),
              let url = URLComponents(string: String(parts[1])) else {
            reply(connection, accepted: false); return
        }
        let items = url.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, states.first?.value == state else { reply(connection, accepted: false); return }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty, !items.contains(where: { $0.name == "error" }) else {
            reply(connection, accepted: true)
            finish(.failure(GoogleCalendarError.cancelled))
            return
        }
        reply(connection, accepted: true)
        finish(.success((code, redirect)))
    }

    private func reply(_ connection: NWConnection, accepted: Bool) {
        connections[ObjectIdentifier(connection)] = nil
        let body = accepted ? "Return to Bark to finish connecting Calendar." : "Invalid Calendar callback."
        let status = accepted ? "200 OK" : "400 Bad Request"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func close(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = nil
        connection.cancel()
    }

    private func finish(_ result: Result<(String, String), Error>) {
        guard let completion else { return }
        self.completion = nil
        timeout?.cancel()
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        completion.resume(with: result)
    }
}
