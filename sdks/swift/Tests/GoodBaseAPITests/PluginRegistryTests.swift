import Foundation
import GoodBaseMobile
import Testing

private func fixture(_ name: String) throws -> Data {
    guard let fixturesRoot = Bundle.module.url(forResource: "Fixtures", withExtension: nil) else {
        throw CocoaError(.fileNoSuchFile)
    }
    return try Data(contentsOf: fixturesRoot.appending(path: name))
}

@MainActor @Test func destinationsRequireCurrentDiscovery() throws {
    let included = try fixture("native_plugin/included-pages.json")
    let north = try PluginDiscovery(accountID: "north", data: included)
    let page = try #require(north.pages.first)
    #expect(page.pluginID == "acme.native")
    #expect(page.key == "overview")
    #expect(page.read.id == "read")
    #expect(page.generation == "fixture-generation")

    var registry = PluginRegistry<String>()
    func resolve(_ discovery: PluginDiscovery) -> String? {
        registry.destination(for: page, in: discovery) { "fallback: " + $0.read.id }
    }
    #expect(resolve(north) == "fallback: read")
    try registry.register(pluginID: "other", page: "overview") { _ in "other" }
    #expect(resolve(north) == "fallback: read")
    try registry.register(pluginID: "acme.native", page: "overview") { $0.accountID }
    #expect(throws: PluginRegistryError.duplicateDestination) {
        try registry.register(pluginID: "acme.native", page: "overview") { _ in "duplicate" }
    }
    #expect(resolve(north) == "north")
    let south = try PluginDiscovery(accountID: "south", data: included)
    #expect(resolve(south) == nil)
    let current = try #require(south.pages.first)
    #expect(registry.destination(for: current, in: south) { _ in "fallback" } == "south")
    let excluded = try PluginDiscovery(accountID: "north", data: fixture("native_plugin/excluded-pages.json"))
    #expect(resolve(excluded) == nil)
    let changed = String(decoding: included, as: UTF8.self).replacingOccurrences(of: "fixture-generation", with: "new")
    #expect(try resolve(PluginDiscovery(accountID: "north", data: Data(changed.utf8))) == nil)
}

@Test func onlyAuthorizedOperationsReachPages() throws {
    let inventory = try fixture("plugins/management.json")
    #expect(throws: DecodingError.self) { try PluginDiscovery(accountID: "north", data: inventory) }
    func discover(reads: [String], actions: [String]) throws -> PluginDiscovery {
        let json = """
        {"data":[{"id":"example","generation":"g","reads":\(reads),"actions":\(actions),
          "pages":[{"key":"all","label":"All","order":1,"read":"list","actions":["edit","missing","list"]}],
          "operations":[{"id":"list","kind":"read","version":1,"input":{},"output":{}},
                        {"id":"edit","kind":"write","version":2,"input":{"done":"boolean"},"output":{}}]}]}
        """
        return try PluginDiscovery(accountID: "north", data: Data(json.utf8))
    }
    #expect(try discover(reads: [], actions: ["edit"]).pages.isEmpty)
    #expect(try discover(reads: ["list"], actions: []).pages.first?.actions.isEmpty == true)
    let page = try #require(discover(reads: ["list"], actions: ["edit", "missing", "list"]).pages.first)
    #expect(page.actions.map(\.id) == ["edit"])
    #expect(page.actions.first?.input["done"] == "boolean")
}
