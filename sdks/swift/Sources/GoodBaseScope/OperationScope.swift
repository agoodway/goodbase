import Foundation
import HTTPTypes
import Kouch
import OpenAPIRuntime

@MainActor public protocol QueryInvalidating {
    func invalidate(_ prefix: QueryKey) async
}

extension QueryClient: QueryInvalidating {
    public func invalidate(_ prefix: QueryKey) async {
        await invalidateQueries(.init(queryKey: prefix))
    }
}

// Phoenix timestamps can have second or microsecond precision.
public struct PhoenixDates: DateTranscoder, Sendable {
    public init() {}
    public func encode(_ date: Date) throws -> String { date.ISO8601Format() }
    public func decode(_ string: String) throws -> Date {
        try Date.ISO8601FormatStyle(includingFractionalSeconds: string.contains(".")).parse(string)
    }
}

public struct OperationScope: ClientMiddleware, Sendable {
    private let prefix: [QueryKeyValue]
    private let accountSlug: String?

    public init(_ audience: String, serverURL: URL, userID: String?, accountID: String? = nil, accountSlug: String? = nil) {
        prefix = [.string(audience), .string(serverURL.absoluteString), userID.map(QueryKeyValue.string) ?? .null,
                  accountID.map(QueryKeyValue.string) ?? .null]
        self.accountSlug = accountSlug
    }

    public func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[HTTPField.Name("X-Goodbase-Account")!] = accountSlug
        return try await next(request, body, baseURL)
    }

    public var scopeKey: QueryKey { QueryKey(prefix) }

    public func key(_ resource: String, _ arguments: QueryKeyValue...) -> QueryKey {
        QueryKey(prefix + [.string(resource)] + arguments)
    }

    public func argument(_ value: some Encodable) throws -> QueryKeyValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return .string(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
