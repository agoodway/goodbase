import Kouch
import Observation

/// One visible list. Each refresh supersedes earlier requests, including pagination.
@MainActor @Observable public final class Pages<Input, Row> {
    public private(set) var items: [Row]?
    public private(set) var loading = false
    public private(set) var missingPage = false
    public var hasMore: Bool { next != nil }
    private var next: Input?
    private var version = 0

    public init() {}

    public func reset() {
        version += 1
        items = nil
        next = nil
        missingPage = false
        loading = false
    }

    public func load<Page: Codable & Sendable>(
        _ first: Input, more: Bool = false, cache: OfflineQueries, online: Bool,
        query: (Input) throws -> QueryOptions<Page>, nextPage: (Input, Page) -> Input?, rows: (Page) -> [Row]
    ) async throws {
        guard !more || !loading, let input = more ? next : first else { return }
        version += 1
        let request = version
        loading = true
        defer { if request == version { loading = false } }
        let options = try query(input)
        if !more, items == nil, let saved = await cache.saved(options), request == version {
            items = rows(saved)
            next = nextPage(input, saved)
        }
        guard request == version, !Task.isCancelled, online || more else { return }
        let result = online ? try await cache.fetch(options, force: true) : await cache.saved(options)
        guard request == version, !Task.isCancelled else { return }
        missingPage = result == nil
        guard let result else { next = nil; return }
        items = (more ? items ?? [] : []) + rows(result)
        next = nextPage(input, result)
    }
}
