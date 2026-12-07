import Foundation
import Testing
@testable import Fast

/// A route of your own: where it may point, the header it asks with, the
/// key it keeps, and the route that outlives a relaunch.
@MainActor
@Suite(.serialized)
struct AgentRouteTests {
    // MARK: - the address

    @Test func addressRules() {
        #expect((try? RouteURL.clean("https://gateway.example/v1").get()) != nil)
        #expect((try? RouteURL.clean("http://localhost:20128").get()) != nil)
        #expect((try? RouteURL.clean("http://127.0.0.1:20128").get()) != nil)
        #expect((try? RouteURL.clean("http://[::1]:20128").get()) != nil)
        #expect(RouteURL.clean("http://192.168.1.9:20128") == .failure(.insecure))
        #expect(RouteURL.clean("") == .failure(.blank))
        #expect(RouteURL.clean("gateway.example") == .failure(.scheme))
        #expect(RouteURL.clean("ftp://gateway.example") == .failure(.scheme))
        #expect(RouteURL.clean("https://user:pw@gateway.example") == .failure(.credentials))
        #expect(RouteURL.clean("https://gateway.example?x=1") == .failure(.query))
        #expect(RouteURL.clean("https://gateway.example#frag") == .failure(.fragment))
    }

    @Test func versionIsAddedOnce() throws {
        let bare = try RouteURL.clean("http://127.0.0.1:20128").get()
        let versioned = try RouteURL.clean("http://127.0.0.1:20128/v1").get()
        let prefixed = try RouteURL.clean("https://gateway.example/router/v1").get()
        #expect(RouteURL.api(bare, "models").absoluteString == "http://127.0.0.1:20128/v1/models")
        #expect(RouteURL.api(versioned, "models").absoluteString == "http://127.0.0.1:20128/v1/models")
        #expect(RouteURL.api(prefixed, "models").absoluteString == "https://gateway.example/router/v1/models")
    }

    // MARK: - asking the gateway

    @Test func claudeAsksWithItsOwnHeader() async throws {
        defer { Stub.reset() }
        let route = try route(agent: .claude, base: "http://127.0.0.1:20128/v1")
        Stub.answer(200)
        #expect(await AgentRouteCheck.run(route, key: "gw-key", session: session()) == .taken)
        let asked = try #require(Stub.seen.first)
        #expect(asked.url?.absoluteString == "http://127.0.0.1:20128/v1/models")
        #expect(asked.value(forHTTPHeaderField: "x-api-key") == "gw-key")
        #expect(asked.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(asked.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func chatgptAsksWithBearer() async throws {
        defer { Stub.reset() }
        let route = try route(agent: .chatgpt, base: "http://127.0.0.1:20128")
        Stub.answer(200)
        #expect(await AgentRouteCheck.run(route, key: "gw-key", session: session()) == .taken)
        let asked = try #require(Stub.seen.first)
        #expect(asked.url?.absoluteString == "http://127.0.0.1:20128/v1/models")
        #expect(asked.value(forHTTPHeaderField: "Authorization") == "Bearer gw-key")
    }

    @Test func statusIsAboutTheKeyNotReachability() async throws {
        defer { Stub.reset() }
        let route = try route(agent: .claude)
        for (code, said) in [(200, AgentKey.Check.taken), (401, .refused), (403, .refused),
                             (404, .taken), (500, .unreachable)] {
            Stub.answer(code)
            #expect(await AgentRouteCheck.run(route, key: "gw-key", session: session()) == said, "HTTP \(code)")
        }
    }

    @Test func aRedirectIsNotFollowed() async throws {
        defer { Stub.reset() }
        let route = try route(agent: .claude)
        Stub.answer(302, headers: ["Location": "https://elsewhere.example/v1/models"])
        let session = URLSession(configuration: Stub.configuration, delegate: AgentKey.session.delegate, delegateQueue: nil)
        #expect(await AgentRouteCheck.run(route, key: "gw-key", session: session) == .unreachable)
        #expect(Stub.seen.count == 1)
    }

    // MARK: - kept, and kept apart

    @Test func aRouteKeepsItsKeyAndComesBack() async throws {
        defer { Stub.reset(); clearStoredRoutes() }
        clearStoredRoutes()
        Stub.answer(200)
        let routes = AgentRoutes(load: false)
        let said = await routes.add(draft(key: "gw-key"), session: session())
        #expect(said == nil)
        let added = try #require(routes.all.first)
        #expect(AgentKey.secret(added.id) == "gw-key")

        let reloaded = AgentRoutes()
        #expect(reloaded.all == routes.all)
    }

    /// Two gateways serving the same combo name, on one key: separate rows,
    /// separate keys, no "already here".
    @Test func routesWithTheSameModelOrKeyStaySeparate() async throws {
        defer { Stub.reset(); clearStoredRoutes() }
        clearStoredRoutes()
        Stub.answer(200)
        let routes = AgentRoutes(load: false)
        #expect(await routes.add(draft(key: "one-key"), session: session()) == nil)
        #expect(await routes.add(draft(key: "one-key"), session: session()) == nil)
        #expect(routes.all.count == 2)
        #expect(Set(routes.all.map(\.id)).count == 2)
        #expect(Set(routes.all.map(\.model)).count == 1)

        let first = routes.all[0]
        routes.remove(first.id)
        #expect(AgentKey.secret(first.id) == nil)
        #expect(routes.all.count == 1)
    }

    @Test func aKeychainThatRefusesLeavesNothingBehind() async throws {
        defer { unsetenv("YAB_KEYCHAIN_FAIL"); Stub.reset(); clearStoredRoutes() }
        clearStoredRoutes()
        Stub.answer(200)
        setenv("YAB_KEYCHAIN_FAIL", "1", 1)
        let routes = AgentRoutes(load: false)
        let said = await routes.add(draft(key: "gw-key"), session: session())
        #expect(said == "This Mac's keychain didn't keep the key. Nothing was added.")
        #expect(routes.all.isEmpty)
    }

    @Test func aRefusedKeyAddsNothing() async throws {
        defer { Stub.reset(); clearStoredRoutes() }
        clearStoredRoutes()
        Stub.answer(401)
        let routes = AgentRoutes(load: false)
        #expect(await routes.add(draft(key: "wrong"), session: session())
                == "The gateway didn't take this key. Check it and paste it again.")
        #expect(routes.all.isEmpty)
    }

    @Test func aBadAddressIsSaidBeforeTheKeyIsSent() async throws {
        defer { Stub.reset(); clearStoredRoutes() }
        clearStoredRoutes()
        Stub.answer(200)
        let routes = AgentRoutes(load: false)
        var bad = draft(key: "gw-key")
        bad.base = "http://192.168.1.9:20128"
        #expect(await routes.add(bad, session: session()) == RouteURL.Trouble.insecure.words)
        #expect(Stub.seen.isEmpty)
    }

    /// A name that starts with 127. is remote; only a dotted quad is loopback.
    @Test func aNameStartingWith127IsNotLoopback() {
        #expect(RouteURL.clean("http://127.gateway.example") == .failure(.insecure))
        #expect((try? RouteURL.clean("http://127.0.0.2:20128").get()) != nil)
        for host in ["127.0.0.1", "127.13.2.9", "[::1]", "localhost"] { #expect(RouteURL.loopback(host)) }
        for host in ["127.gateway.example", "128.0.0.1", "127.0.0", "127.0.0.1.example", "10.0.0.1"] {
            #expect(!RouteURL.loopback(host), "\(host)")
        }
    }

    /// Dropping an id that is not a route's must not clear an account's key.
    @Test func removingSomeoneElsesIDKeepsTheirKey() async throws {
        defer { Stub.reset(); clearStoredRoutes() }
        clearStoredRoutes()
        AgentKey.keep("account.elsewhere", key: "account-key")
        let routes = AgentRoutes(load: false)
        routes.remove("account.elsewhere")
        #expect(AgentKey.secret("account.elsewhere") == "account-key")
        AgentKey.keep("account.elsewhere", key: nil)
    }

    /// A save the keychain refuses must not replace the key still in memory.
    @Test func aRefusedSaveLeavesTheOldKeyReadable() {
        defer { unsetenv("YAB_KEYCHAIN_FAIL"); AgentKey.keep(claude: nil) }
        AgentKey.keep(claude: "old-key")
        setenv("YAB_KEYCHAIN_FAIL", "1", 1)
        #expect(!AgentKey.keep(claude: "new-key"))
        #expect(AgentKey.claude() == "old-key")
    }

    @Test func aRefusedRouteSaveLeavesTheOldKeyReadable() {
        defer { unsetenv("YAB_KEYCHAIN_FAIL"); AgentKey.keep("route.x", key: nil) }
        AgentKey.keep("route.x", key: "old-key")
        setenv("YAB_KEYCHAIN_FAIL", "1", 1)
        #expect(!AgentKey.keep("route.x", key: "new-key"))
        #expect(AgentKey.secret("route.x") == "old-key")
    }


    // MARK: - pieces

    private func draft(key: String) -> AgentRoutes.Draft {
        AgentRoutes.Draft(name: "Local router", agent: .claude, base: "http://127.0.0.1:20128/v1",
                          model: "workhorse", key: key)
    }

    private func route(agent: AgentRoute.Agent, base: String = "http://127.0.0.1:20128") -> AgentRoute {
        AgentRoute(id: "route.test", name: "Test", agent: agent, base: base, model: "workhorse")
    }

    private func session() -> URLSession {
        URLSession(configuration: Stub.configuration)
    }

    private func clearStoredRoutes() {
        Store.settings.removeObject(forKey: "routes.custom")
    }
}

/// Answers every request in the test world, and remembers what it was asked.
private final class Stub: URLProtocol {
    nonisolated(unsafe) static var code = 500
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var seen: [URLRequest] = []

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return configuration
    }

    static func answer(_ code: Int, headers: [String: String] = [:]) {
        self.code = code
        self.headers = headers
        seen = []
    }

    static func reset() {
        code = 500
        headers = [:]
        seen = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Stub.seen.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: Stub.code, httpVersion: "HTTP/1.1",
                                       headerFields: Stub.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
