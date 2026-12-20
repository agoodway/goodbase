import Foundation

public struct DeepLink: Equatable, Sendable {
    public let slug: String
    public let accountID: String?
    public let destination: [String]

    public init?(_ url: URL, configuration: AppConfiguration, accountID: String? = nil) {
        guard url.user == nil, url.password == nil else { return nil }
        let server = configuration.server
        var parts = url.pathComponents.filter { $0 != "/" }
        if url.scheme == configuration.scheme, url.host == "accounts", url.port == nil {
            parts.insert("accounts", at: 0)
        } else {
            guard url.scheme == server.scheme, url.host == server.host, url.port == server.port else { return nil }
            if parts.first == "dashboard" { parts.removeFirst() }
        }
        guard parts.count >= 2, parts[0] == "accounts",
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }),
              parts[1].wholeMatch(of: /[a-z0-9]+(?:-[a-z0-9]+)*/) != nil else { return nil }
        self.slug = parts[1]
        self.accountID = accountID
        destination = Array(parts.dropFirst(2))
    }

    public init?(push: [AnyHashable: Any], configuration: AppConfiguration) {
        guard let slug = push["account_slug"] as? String, let id = push["account_id"] as? String else { return nil }
        let fallback = configuration.server.appending(components: "accounts", slug, "notifications")
        let target = (push["path"] as? String).flatMap { URL(string: $0, relativeTo: configuration.server)?.absoluteURL }
        let route = target.flatMap { DeepLink($0, configuration: configuration, accountID: id) }
        guard let link = route ?? DeepLink(fallback, configuration: configuration, accountID: id), link.slug == slug else { return nil }
        self = link
    }
}
