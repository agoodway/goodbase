import CryptoKit
import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import Security

public struct AppConfiguration: Sendable {
    public let server: URL
    public let clientID: String
    public let scheme: String
    public var callback: String { "\(scheme):/oauth/callback" }

    public init(server: URL, clientID: String, scheme: String) {
        self.server = server
        self.clientID = clientID
        self.scheme = scheme
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

public struct SignInRequest: Sendable {
    let configuration: AppConfiguration
    let verifier = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64URL }
    let state = UUID().uuidString

    public init(_ configuration: AppConfiguration) { self.configuration = configuration }

    public var url: URL {
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        return configuration.server.appending(path: "oauth/authorize").appending(queryItems: [
            .init(name: "client_id", value: configuration.clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: configuration.callback),
            .init(name: "resource", value: configuration.server.appending(path: "api/v1").absoluteString),
            .init(name: "scope", value: "api:read api:write"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "state", value: state),
        ])
    }

    func code(from callback: URL) throws -> String {
        guard var parts = URLComponents(url: callback, resolvingAgainstBaseURL: false) else { throw LoginError.callback }
        let items = parts.queryItems ?? []
        parts.query = nil
        func single(_ name: String) -> String? {
            let values = items.filter { $0.name == name }
            return values.count == 1 ? values[0].value : nil
        }
        guard parts.string == configuration.callback, single("state") == state,
              !items.contains(where: { $0.name == "error" }),
              let issuer = single("iss"), issuer.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == configuration.server.absoluteString,
              let code = single("code"), !code.isEmpty else { throw LoginError.callback }
        return code
    }
}

public enum LoginError: Error {
    case callback, rejected, unavailable, keychain
}

private struct Credential: Codable {
    let session: UUID
    let access: String
    let refresh: String?
    let expires: Date
}

private struct Vault {
    let name: String
    var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Bundle.main.bundleIdentifier ?? "GoodBase",
         kSecAttrAccount as String: name]
    }

    func read() throws -> Credential? {
        var query = key
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw LoginError.keychain }
        return try JSONDecoder().decode(Credential.self, from: data)
    }

    func save(_ value: Credential?) throws {
        guard let value else {
            let status = SecItemDelete(key as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw LoginError.keychain }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(value),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LoginError.keychain }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor Authorization {
    private let configuration: AppConfiguration
    private let vault: Vault
    private let session: URLSession
    private var credential: Credential?
    private var refresh: Task<Credential, Error>?
    public nonisolated let transport: URLSessionTransport

    public init(_ configuration: AppConfiguration) {
        self.configuration = configuration
        vault = Vault(name: "\(configuration.server)|\(configuration.clientID)")
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 15
        settings.httpShouldSetCookies = false
        settings.urlCache = nil
        let session = URLSession(configuration: settings, delegate: NoRedirect(), delegateQueue: nil)
        self.session = session
        transport = URLSessionTransport(configuration: .init(session: session))
    }

    public func restore() throws -> UUID? {
        credential = try vault.read()
        return credential?.session
    }

    public func signIn(_ login: SignInRequest, callback: URL) async throws -> UUID {
        let value = try await token(["grant_type": "authorization_code", "code": try login.code(from: callback),
                                     "redirect_uri": configuration.callback, "code_verifier": login.verifier])
        try vault.save(value)
        credential = value
        return value.session
    }

    private func post(_ path: String, _ parameters: [String: String]) async throws -> (Data, Int) {
        var request = URLRequest(url: configuration.server.appending(path: "oauth/\(path)"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var form = URLComponents()
        form.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
            + [.init(name: "client_id", value: configuration.clientID)]
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (body, response) = try await session.data(for: request)
        return (body, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func token(_ fields: [String: String], replacing old: Credential? = nil) async throws -> Credential {
        struct Response: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Int
        }
        var fields = fields
        fields["resource"] = configuration.server.appending(path: "api/v1").absoluteString
        let (body, status) = try await post("token", fields)
        if status == 400 || status == 401 { throw LoginError.rejected }
        guard status == 200 else { throw LoginError.unavailable }
        let result = try JSONDecoder().decode(Response.self, from: body)
        return Credential(session: old?.session ?? UUID(), access: result.access_token,
                          refresh: result.refresh_token ?? old?.refresh,
                          expires: Date().addingTimeInterval(TimeInterval(result.expires_in)))
    }

    fileprivate func access(for id: UUID) async throws -> String {
        guard let old = credential, old.session == id else { throw LoginError.rejected }
        if old.expires.timeIntervalSinceNow > 45 { return old.access }
        guard let refreshToken = old.refresh else { throw LoginError.rejected }
        if let refresh { return try await refresh.value.access }
        let task = Task {
            defer { refresh = nil }
            let result = try await token(["grant_type": "refresh_token", "refresh_token": refreshToken], replacing: old)
            guard credential?.session == id else { throw LoginError.rejected }
            try vault.save(result)
            credential = result
            return result
        }
        refresh = task
        return try await task.value.access
    }

    public func signOut() throws {
        try vault.save(nil)
        refresh?.cancel()
        refresh = nil
        let old = credential
        credential = nil
        if let old {
            Task {
                _ = try? await post("revoke", ["token": old.refresh ?? old.access,
                                               "token_type_hint": old.refresh == nil ? "access_token" : "refresh_token"])
            }
        }
    }
}

public enum RequestFailure: Error, Equatable {
    case offline, expired, forbidden, missing, conflict, server

    public static func classify(_ error: any Error) -> Self {
        if let client = error as? ClientError { return classify(client.underlyingError) }
        if let failure = error as? Self { return failure }
        if let url = error as? URLError, [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
                                          .cannotFindHost, .timedOut, .dnsLookupFailed].contains(url.code) { return .offline }
        return .server
    }
}

public struct Bearer: ClientMiddleware {
    let authorization: Authorization
    let id: UUID
    let expired: @MainActor @Sendable () -> Void

    public init(_ authorization: Authorization, id: UUID, expired: @escaping @MainActor @Sendable () -> Void) {
        self.authorization = authorization
        self.id = id
        self.expired = expired
    }

    public func intercept(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
                          next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)) async throws -> (HTTPResponse, HTTPBody?) {
        do {
            var request = request
            request.headerFields[.authorization] = "Bearer \(try await authorization.access(for: id))"
            let response = try await next(request, body, baseURL)
            switch response.0.status.code {
            case 401: await expired(); throw RequestFailure.expired
            case 403: throw RequestFailure.forbidden
            case 404: throw RequestFailure.missing
            case 409: throw RequestFailure.conflict
            default: return response
            }
        } catch LoginError.rejected {
            await expired()
            throw RequestFailure.expired
        }
    }
}
