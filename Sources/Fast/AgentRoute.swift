import Foundation
import SwiftUI
import YabStore

/// A gateway of your own, such as a router on this Mac: a base URL, one
/// agent's protocol, one model ID, and a key kept under the route's id
/// (AgentKey). Routes stay out of PlanAccounts and ProviderConsent: nothing
/// picks one unless a choice names it, which ModelChoice does once a route
/// can be chosen (PR1c). The bench's routeadd and routdrop are the way in
/// until then.
struct AgentRoute: Codable, Identifiable, Equatable {
    enum Agent: String, Codable, CaseIterable {
        case claude, chatgpt
        /// The CLI that speaks its protocol.
        var cli: String { self == .chatgpt ? "codex" : "claude" }
        /// Yab's name for the plan, as every list says it.
        var name: String { self == .chatgpt ? "ChatGPT" : "Claude" }
    }

    var id: String
    var name: String
    var agent: Agent
    /// As typed: scheme, host, port, any path prefix, no trailing slash.
    var base: String
    /// The gateway's own ID for the model. Opaque on purpose: a combo name
    /// says nothing about which model answers.
    var model: String
}

/// Where a route may point, and the versioned path Yab asks under it.
enum RouteURL {
    enum Trouble: String, Error, Equatable {
        case blank, scheme, host, credentials, query, fragment, insecure

        var words: String {
            switch self {
            case .blank: "Paste the gateway's address."
            case .scheme: "The address starts with https://, or http:// for this Mac."
            case .host: "The address has no host in it."
            case .credentials: "Take the user name and password out of the address; the key is its own field."
            case .query: "Take the query off the address; Yab asks the fixed paths itself."
            case .fragment: "Take the # part off the address."
            case .insecure: "Only http:// on this Mac; a gateway on another Mac needs https://."
            }
        }
    }

    /// The address as a route may keep it. HTTPS anywhere, plain HTTP only
    /// for loopback: the key rides every request.
    static func clean(_ text: String) -> Result<URL, Trouble> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.blank) }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return .failure(.scheme) }
        guard scheme == "https" || scheme == "http" else { return .failure(.scheme) }
        guard let host = url.host, !host.isEmpty else { return .failure(.host) }
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard (parts?.user ?? "").isEmpty, (parts?.password ?? "").isEmpty else { return .failure(.credentials) }
        guard url.query == nil else { return .failure(.query) }
        guard url.fragment == nil else { return .failure(.fragment) }
        if scheme == "http", !loopback(host) { return .failure(.insecure) }
        return .success(url)
    }

    /// A dotted quad in 127.0.0.0/8, quoted or not. `hasPrefix("127.")` alone
    /// also takes `127.gateway.example`, which is remote and not loopback.
    static func loopback(_ host: String) -> Bool {
        var host = host.lowercased()
        if host.hasPrefix("[") { host.removeFirst(); if host.hasSuffix("]") { host.removeLast() } }
        if host == "localhost" || host == "::1" { return true }
        let quad = host.split(separator: ".", omittingEmptySubsequences: false)
        return quad.count == 4 && quad[0] == "127"
            && quad.allSatisfy { $0.count <= 3 && $0.allSatisfy(\.isNumber) && UInt8($0) != nil }
    }

    /// The base and one of Yab's own paths, the version added exactly once:
    /// a base that already ends in /v1 gets /models, any other gets
    /// /v1/models. Any prefix the person wrote stays.
    static func api(_ base: URL, _ path: String) -> URL {
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        let versioned = base.path.hasSuffix("/v1")
        return URL(string: text + (versioned ? "/" : "/v1/") + path)!
    }
}

/// Whether a gateway takes this key, asked the way the agent asks: the
/// same header, the same versioned path, and no redirect followed.
enum AgentRouteCheck {
    static func run(_ route: AgentRoute, key: String, session: URLSession = AgentKey.session) async -> AgentKey.Check {
        guard case let .success(base) = RouteURL.clean(route.base) else { return .unreachable }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .refused }
        var request = URLRequest(url: RouteURL.api(base, "models"), timeoutInterval: 15)
        switch route.agent {
        case .chatgpt:
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        case .claude:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        guard let (_, response) = try? await session.data(for: request), let code = (response as? HTTPURLResponse)?.statusCode
        else { return .unreachable }
        if code == 401 || code == 403 { return .refused }
        // A gateway without a list still takes a key: the model ID is the
        // person's own, never discovery's.
        if code == 200 || code == 404 { return .taken }
        return .unreachable
    }
}

/// The routes kept on this Mac, in the order they were added. A key's last
/// four letters live where AgentKey keeps them; nothing else about a key is
/// ever written down.
@MainActor
final class AgentRoutes: ObservableObject {
    static let shared = AgentRoutes()

    @Published private(set) var all: [AgentRoute] = []

    private static let storeKey = "routes.custom"

    init(load: Bool = true) {
        guard load else { return }
        guard let data = Store.settings.data(forKey: Self.storeKey),
              let routes = try? JSONDecoder().decode([AgentRoute].self, from: data) else { return }
        all = routes
    }

    struct Draft {
        var name: String
        var agent: AgentRoute.Agent
        var base: String
        var model: String
        var key: String
    }

    /// Adds a route once the gateway takes the key and the keychain keeps
    /// it. Nil when it is in; else why not, said under the field.
    func add(_ draft: Draft, session: URLSession = AgentKey.session) async -> String? {
        let base = draft.base.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = draft.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard case let .success(cleaned) = RouteURL.clean(base) else {
            if case let .failure(trouble) = RouteURL.clean(base) { return trouble.words }
            return RouteURL.Trouble.blank.words
        }
        guard !model.isEmpty else { return "Paste the gateway's model ID." }
        guard !key.isEmpty else { return "Paste the gateway's API key." }
        let route = AgentRoute(id: Self.newID(), name: name.isEmpty ? model : name,
                               agent: draft.agent, base: Self.text(cleaned), model: model)
        switch await AgentRouteCheck.run(route, key: key, session: session) {
        case .refused: return "The gateway didn't take this key. Check it and paste it again."
        case .unreachable: return "Couldn't reach the gateway. Check the address and try again."
        case .taken: break
        }
        guard AgentKey.keep(route.id, key: key) else {
            return "This Mac's keychain didn't keep the key. Nothing was added."
        }
        all.append(route)
        save()
        return nil
    }

    /// The bench's way in until Settings offers one: a draft as JSON, the
    /// key from YAB_AGENT_KEY.
    func add(json: String, key: String?, session: URLSession = AgentKey.session) async -> String? {
        struct Given: Decodable { var name: String?; var agent: String; var base: String; var model: String }
        guard let data = json.data(using: .utf8), let given = try? JSONDecoder().decode(Given.self, from: data),
              let agent = AgentRoute.Agent(rawValue: given.agent)
        else { return "routeadd wants {\"name\":…,\"agent\":\"claude\"|\"chatgpt\",\"base\":…,\"model\":…}" }
        return await add(Draft(name: given.name ?? "", agent: agent, base: given.base, model: given.model, key: key ?? ""),
                         session: session)
    }

    func remove(_ id: String) {
        guard all.contains(where: { $0.id == id }) else { return }
        AgentKey.keep(id, key: nil)
        all.removeAll { $0.id == id }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(all) else { return }
        Store.settings.set(data, forKey: Self.storeKey)
    }

    private static func newID() -> String {
        "route." + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
    }

    private static func text(_ url: URL) -> String {
        var text = url.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}
