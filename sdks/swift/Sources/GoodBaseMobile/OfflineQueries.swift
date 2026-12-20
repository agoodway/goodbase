import CryptoKit
import Foundation
import GoodBaseScope
import Kouch

@MainActor public final class OfflineQueries: QueryInvalidating {
    private let client = QueryClient(defaultOptions: .init(retry: false, networkMode: .always))
    private let snapshots: Snapshots
    private var active = true
    private var versions: [QueryKey: Int] = [:]

    public init(session: UUID, directory: URL = .applicationSupportDirectory) {
        snapshots = Snapshots(root: directory.appending(path: "GoodBase/\(session.uuidString)", directoryHint: .isDirectory))
    }

    public func saved<T: Codable>(_ query: QueryOptions<T>) async -> T? {
        guard active, query.config.meta?["persist"] as? Bool == true else { return nil }
        let version = version(for: query.key)
        let result = await snapshots.read(query.key, as: T.self)
        return active && self.version(for: query.key) == version ? result : nil
    }

    public func fetch<T: Codable>(_ query: QueryOptions<T>, force: Bool = false) async throws -> T {
        guard active else { throw CancellationError() }
        let version = version(for: query.key)
        var options = query
        if force {
            options.config.staleTime = .zero
            // Kouch shares an in-flight request even when staleTime is zero.
            if client.isFetching(.init(queryKey: query.key, exact: true)) > 0 {
                await client.prefetchQuery(options)
                try Task.checkCancellation()
                guard active, self.version(for: query.key) == version else { throw CancellationError() }
            }
        }
        let result: T
        do { result = try await client.fetchQuery(options) }
        catch is Kouch.CancelledError { throw CancellationError() }
        try Task.checkCancellation()
        guard active, self.version(for: query.key) == version else { throw CancellationError() }
        if query.config.meta?["persist"] as? Bool == true {
            await snapshots.write(result, key: query.key)
            guard active, self.version(for: query.key) == version else { throw CancellationError() }
        }
        return result
    }

    // A removed account or a successful write must also retire reads already in flight.
    private func version(for key: QueryKey) -> Int {
        versions[key.scope, default: 0] + versions[key.resource, default: 0]
    }

    public func invalidate(_ prefix: QueryKey) async {
        versions[prefix, default: 0] += 1
        client.removeQueries(.init(queryKey: prefix))
        await snapshots.remove(prefix)
    }

    public func clear() async {
        active = false
        client.clear()
        await snapshots.clear()
    }
}

private extension QueryKey {
    // OperationScope keys begin with audience, server, session, account and resource.
    var scope: QueryKey { QueryKey(Array(elements.prefix(4))) }
    var resource: QueryKey { QueryKey(Array(elements.prefix(5))) }

    func digest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }
}

private actor Snapshots {
    private let root: URL
    private let manager = FileManager.default
    private let lifetime: TimeInterval = 30 * 24 * 60 * 60
    private let capacity = 32 * 1024 * 1024

    init(root: URL) { self.root = root }

    private func file(_ key: QueryKey) throws -> URL {
        try root.appending(path: "\(key.scope.digest()).\(key.resource.digest()).\(key.digest())")
    }

    func read<T: Decodable & Sendable>(_ key: QueryKey, as type: T.Type) -> T? {
        guard let url = try? file(key),
              let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
        guard date.timeIntervalSinceNow > -lifetime else {
            try? manager.removeItem(at: url)
            return nil
        }
        return try? JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    func write<T: Encodable & Sendable>(_ result: T, key: QueryKey) {
        guard let url = try? file(key) else { return }
        do {
            var folder = root
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try folder.setResourceValues(attributes)
            try JSONEncoder().encode(result).write(to: url, options: [.atomic, .completeFileProtection])
            prune()
        } catch {
            try? manager.removeItem(at: url)
        }
    }

    private func prune() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        var remaining = capacity
        let files = urls.compactMap { url -> (URL, Date, Int)? in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
        }
        for (url, date, size) in files.sorted(by: { $0.1 > $1.1 }) {
            if date.timeIntervalSinceNow <= -lifetime || size > remaining || !url.lastPathComponent.contains(".") {
                try? manager.removeItem(at: url)
            } else { remaining -= size }
        }
    }

    func remove(_ prefix: QueryKey) {
        guard let scope = try? prefix.scope.digest(), let resource = try? prefix.resource.digest(),
              let files = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        let start = prefix == prefix.scope ? "\(scope)." : "\(scope).\(resource)."
        for file in files where file.lastPathComponent.hasPrefix(start) { try? manager.removeItem(at: file) }
    }

    func clear() { try? manager.removeItem(at: root) }
}
