import Foundation
@testable import GoodBaseMobile
import Kouch
import Testing

private let config = AppConfiguration(server: URL(string: "https://app.example")!, clientID: "test", scheme: "org.example.ios")

@Test func signInBindsCallbackToBrowserRequest() throws {
    let login = SignInRequest(config)
    let items = try #require(URLComponents(url: login.url, resolvingAgainstBaseURL: false)?.queryItems)
    let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    #expect(query["resource"] == "https://app.example/api/v1")
    #expect(query["code_challenge_method"] == "S256")
    #expect(query["code_challenge"]?.count == 43)
    #expect(query["redirect_uri"] == "org.example.ios:/oauth/callback")
    let callback = URL(string: "org.example.ios:/oauth/callback?code=example&state=\(login.state)&iss=https://app.example")!
    #expect(try login.code(from: callback) == "example")
    #expect(throws: LoginError.callback) { try SignInRequest(config).code(from: callback) }
    #expect(throws: LoginError.callback) { try login.code(from: callback.appending(queryItems: [.init(name: "code", value: "second")])) }
    let wrong = URL(string: "org.example.ios:/oauth/callback?code=example&state=\(login.state)&iss=https://other.example")!
    #expect(throws: LoginError.callback) { try login.code(from: wrong) }
}

@Test func pushAndBrowserLinksStayInTheirAccount() throws {
    let native = try #require(DeepLink(URL(string: "org.example.ios://accounts/north-west/files")!, configuration: config))
    #expect(native.slug == "north-west")
    #expect(native.destination == ["files"])
    #expect(DeepLink(URL(string: "https://app.example/dashboard/accounts/north-west/files")!, configuration: config) == native)
    #expect(DeepLink(URL(string: "https://other.example/accounts/north-west/files")!, configuration: config) == nil)
    #expect(DeepLink(URL(string: "org.example.ios:/oauth/callback")!, configuration: config) == nil)
    var payload = ["account_slug": "north-west", "account_id": "id"]
    #expect(DeepLink(push: payload, configuration: config)?.destination == ["notifications"])
    payload["path"] = "/dashboard/accounts/north-west/settings/notifications"
    let settings = try #require(DeepLink(push: payload, configuration: config))
    #expect(settings.accountID == "id")
    #expect(settings.destination == ["settings", "notifications"])
    payload["path"] = "/accounts/south/files"
    #expect(DeepLink(push: payload, configuration: config) == nil)
}

@MainActor @Test func offlineQueriesSurviveRelaunchButNotSignOut() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    let first = OfflineQueries(session: id, directory: root)
    let page = QueryOptions(key: ["north", "files"], staleTime: .infinity, meta: ["persist": true]) { _ in ["first"] }
    let ephemeral = QueryOptions(key: ["north", "temporary"]) { _ in "private" }
    _ = try await first.fetch(page)
    _ = try await first.fetch(ephemeral)
    let restored = OfflineQueries(session: id, directory: root)
    #expect(await restored.saved(page) == ["first"])
    #expect(await OfflineQueries(session: UUID(), directory: root).saved(page) == nil)
    #expect(try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.split(separator: "/").count == 3 }.count == 1)
    let newer = QueryOptions(key: page.key, meta: ["persist": true]) { _ in ["second"] }
    _ = try await first.fetch(newer, force: true)
    #expect(await restored.saved(page) == ["second"])
    await first.clear()
    #expect(await restored.saved(page) == nil)
}

@MainActor @Test func invalidationCancelsLiveRefreshWithoutReportingAnError() async throws {
    let cache = OfflineQueries(session: UUID())
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (release, finish) = AsyncStream<Void>.makeStream()
    let query = QueryOptions(key: ["account", "server", "user", "north", "inbox", "all"], meta: ["persist": true]) { _ in
        signal.finish()
        for await _ in release {}
        return ["stale"]
    }
    let refresh = Task { try await cache.fetch(query) }
    for await _ in started {}
    await cache.invalidate(["account", "server", "user", "north", "inbox"])
    finish.finish()
    await #expect(throws: CancellationError.self) { try await refresh.value }
    #expect(await cache.saved(query) == nil)
    await cache.clear()
}

@MainActor @Test func joinRefreshStartsAfterAnOverlappingRead() async throws {
    let cache = OfflineQueries(session: UUID())
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (release, finish) = AsyncStream<Void>.makeStream()
    let old = QueryOptions(key: ["inbox"], meta: ["persist": true]) { _ in
        signal.finish()
        for await _ in release {}
        return ["old"]
    }
    let initial = Task { try await cache.fetch(old, force: true) }
    for await _ in started {}
    let joined = QueryOptions(key: old.key, meta: ["persist": true]) { _ in ["new", "old"] }
    Task { @MainActor in finish.finish() }
    #expect(try await cache.fetch(joined, force: true) == ["new", "old"])
    _ = try await initial.value
    #expect(await cache.saved(joined) == ["new", "old"])
    await cache.clear()
}

@MainActor @Test func reconnectReplacesOfflinePagesAndTheirCursor() async throws {
    let cache = OfflineQueries(session: UUID())
    let pages = Pages<Int, String>()
    func load(_ value: String, online: Bool, more: Bool = false) async throws {
        try await pages.load(1, more: more, cache: cache, online: online, query: { input in
            QueryOptions(key: ["tasks", .string(String(input))], meta: ["persist": true]) { _ in [value] }
        }, nextPage: { input, rows in input == 1 && rows != ["fresh"] ? 2 : nil }, rows: { $0 })
    }
    try await load("one", online: true)
    try await load("unexpected", online: false, more: true)
    #expect(pages.items == ["one"])
    #expect(pages.missingPage && !pages.hasMore)
    try await load("one", online: true)
    #expect(!pages.missingPage && pages.hasMore)
    try await load("two", online: true, more: true)
    pages.reset()
    try await load("unexpected", online: false)
    try await load("unexpected", online: false, more: true)
    #expect(pages.items == ["one", "two"])
    try await load("fresh", online: true)
    #expect(pages.items == ["fresh"])
    #expect(!pages.hasMore)
    await cache.clear()
}
