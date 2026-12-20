import Foundation
import GoodBaseAPI
import GoodBaseMobile
import HTTPTypes
import Kouch
import OpenAPIRuntime
import Testing

private let server = URL(string: "https://example.org")!
private let header = HTTPField.Name("X-Goodbase-Account")!

private struct Fixture: ClientTransport {
    var slug: String?
    var rejectWrite = false

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        #expect(request.headerFields[header] == slug)
        let path = try #require(request.path)
        let payload: String
        switch path {
        case "/api/v1/accounts":
            payload = #"{"data":[]}"#
        case "/api/v1/files/image/url":
            payload = #"{"data":{"url":"https://example.org/image","expires_in":60,"disposition":"inline"}}"#
        case "/api/v1/me/notifications/read":
            if rejectWrite { return (HTTPResponse(status: .forbidden), nil) }
            payload = #"{"data":{"read_count":1}}"#
        default:
            #expect(path.hasPrefix("/api/v1/me/notifications?"))
            #expect(path.contains("unread=true"))
            #expect(path.contains("limit=10"))
            let cursor = path.contains("after=abc") ? "null" : "\"abc\""
            payload = #"{"data":[],"next_after":\#(cursor)}"#
        }
        return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(payload))
    }
}

private func account(_ slug: String, user: String = "u1", rejectWrite: Bool = false) -> AccountOperations {
    AccountOperations(serverURL: server, userID: user, accountID: "id-" + slug, accountSlug: slug,
                      transport: Fixture(slug: slug, rejectWrite: rejectWrite))
}

@MainActor @Test func fileKeysAndSignedURL() async throws {
    let api = account("alpha")
    let image = try api.fileShow(.init(path: .init(id: "image")))
    let document = try api.fileShow(.init(path: .init(id: "document")))
    #expect(image.key != document.key)
    let url = try await api.fileUrl(.init(path: .init(id: "image"), headers: .init(xGoodbaseAccount: "beta")))
    #expect(url.data.expiresIn == 60)
}

@MainActor @Test func cursorAndScope() async throws {
    let cache = QueryClient(onlineManager: OnlineManager())
    let user = UserOperations(serverURL: server, userID: "u1", transport: Fixture())
    _ = try await cache.fetchQuery(user.accountIndex(.init()))

    let api = account("alpha")
    let input = Operations.notificationIndex.Input(query: .init(unread: true, limit: 10))
    let first = try api.notificationIndex(input)
    #expect(first.config.staleTime == .seconds(30))
    #expect(first.config.meta?["persist"] as? Bool == true)
    let page = try await cache.fetchQuery(first)
    let next = try #require(api.notificationIndexNext(input, after: page))
    let second = try api.notificationIndex(next)
    let end = try await cache.fetchQuery(second)
    #expect(api.notificationIndexNext(next, after: end) == nil)
    let other = try account("beta").notificationIndex(input)
    _ = try await cache.fetchQuery(other)
    let keys = try [first.key, second.key, other.key, api.notificationIndex(.init()).key,
                    account("alpha", user: "u2").notificationIndex(input).key]
    #expect(Set(keys).count == keys.count)

    func invalidated(_ key: QueryKey) -> Bool? {
        cache.getQueryState(key, as: Components.Schemas.NotificationListResponse.self)?.isInvalidated
    }
    let write = Operations.notificationRead.Input(body: .json(.init(ids: ["00000000-0000-0000-0000-000000000001"])))
    await #expect(throws: (any Error).self) {
        try await account("alpha", rejectWrite: true).notificationRead(write, cache: cache)
    }
    #expect(invalidated(first.key) == false)
    let result = try await api.notificationRead(write, cache: cache)
    #expect(result.data.readCount == 1)
    #expect(invalidated(first.key) == true)
    #expect(invalidated(second.key) == true)
    #expect(invalidated(other.key) == false)
}

@MainActor @Test func mutationEvictsAllSavedPagesInOnlyItsOwnAccount() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let session = UUID()
    let cache = OfflineQueries(session: session, directory: directory)
    let api = account("north")
    let input = Operations.notificationIndex.Input(query: .init(unread: true, limit: 10))
    let query = try api.notificationIndex(input)
    let page = try await cache.fetch(query)
    let next = try api.notificationIndex(#require(api.notificationIndexNext(input, after: page)))
    let other = try account("south").notificationIndex(input)
    _ = try await cache.fetch(next)
    _ = try await cache.fetch(other)
    let write = Operations.notificationRead.Input(body: .json(.init(all: true)))
    await #expect(throws: (any Error).self) {
        try await account("north", rejectWrite: true).notificationRead(write, cache: cache)
    }
    #expect(await cache.saved(next) != nil)
    _ = try await api.notificationRead(write, cache: cache)
    let restored = OfflineQueries(session: session, directory: directory)
    #expect(await restored.saved(query) == nil)
    #expect(await restored.saved(next) == nil)
    #expect(await restored.saved(other) != nil)
    await cache.invalidate(account("south").scopeKey)
    #expect(await restored.saved(other) == nil)
}
