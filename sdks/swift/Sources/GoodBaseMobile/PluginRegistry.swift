import Foundation

/// Replace this snapshot on each account or access change. Only the current
/// account's /api/v1/plugins response grants destinations, never inventory.
public struct PluginDiscovery: Sendable {
    public struct Operation: Decodable, Hashable, Sendable {
        public let id: String
        public let kind: String
        public let version: Int
        public let input: [String: String]
        public let output: [String: String]
    }

    public struct Page: Hashable, Sendable {
        public let accountID: String
        public let pluginID: String
        public let generation: String
        public let key: String
        public let label: String
        public let read: Operation
        public let actions: [Operation]
    }

    public let pages: [Page]

    public init(accountID: String, data: Data) throws {
        let response = try JSONDecoder().decode(Response.self, from: data)
        pages = response.data.flatMap { plugin in
            plugin.pages.compactMap { page -> Page? in
                guard plugin.reads.contains(page.read),
                      let read = plugin.operations.first(where: { $0.id == page.read && $0.kind == "read" })
                else { return nil }
                let actions = page.actions.filter(plugin.actions.contains).compactMap { id in
                    plugin.operations.first { $0.id == id && $0.kind == "write" }
                }
                return Page(accountID: accountID, pluginID: plugin.id, generation: plugin.generation,
                            key: page.key, label: page.label, read: read, actions: actions)
            }
        }
    }

    private struct Response: Decodable {
        let data: [Plugin]

        struct Plugin: Decodable {
            let id, generation: String
            let reads, actions: [String]
            let operations: [Operation]
            let pages: [Declaration]
        }

        struct Declaration: Decodable {
            let key, label, read: String
            let actions: [String]
        }
    }
}

public enum PluginRegistryError: Error {
    case duplicateDestination
}

/// Register compiled factories once. Pass fresh discovery when resolving a
/// navigation path so revoked pages cannot reach either renderer.
@MainActor public struct PluginRegistry<Destination> {
    private struct Key: Hashable {
        let pluginID, page: String
    }

    private var factories: [Key: @MainActor (PluginDiscovery.Page) -> Destination] = [:]

    public init() {}

    public mutating func register(pluginID: String, page: String,
                                  destination: @escaping @MainActor (PluginDiscovery.Page) -> Destination) throws {
        let key = Key(pluginID: pluginID, page: page)
        guard factories[key] == nil else { throw PluginRegistryError.duplicateDestination }
        factories[key] = destination
    }

    public func destination(for page: PluginDiscovery.Page, in discovery: PluginDiscovery,
                            fallback: (PluginDiscovery.Page) -> Destination) -> Destination? {
        guard discovery.pages.contains(page) else { return nil }
        let key = Key(pluginID: page.pluginID, page: page.key)
        guard let factory = factories[key] else { return fallback(page) }
        return factory(page)
    }
}
