import Foundation
import OmiLLM
import OmiSecrets
import Synchronization
import Testing

@testable import OmiMCP

@Suite(.serialized)
struct MCPStdioTests {
    @Test func handshakePaginationCallsAndErrors() async throws {
        let transport = StdioTransport(command: try FakeStdioServer.command())
        let client = MCPClient(transport: transport, requestTimeout: .seconds(10))
        let info = try await client.start()
        #expect(info.name == "fake-stdio")
        #expect(info.protocolVersion == "2025-06-18")
        #expect(info.instructions == "Be nice.")
        #expect(info.toolsListChanged)

        let tools = try await client.listTools()   // two pages
        #expect(tools.map(\.name) == ["search_pages", "echo", "create_page"])
        #expect(tools[0].readOnlyHint == true)
        #expect(tools[0].inputSchema["required"]?[0]?.stringValue == "query")

        let echo = try await client.callTool("echo", arguments: ["text": "hi ", "times": 2])
        #expect(echo.text == "hi hi " && !echo.isError)
        let failed = try await client.callTool("fail", arguments: [:])
        #expect(failed.isError && failed.text == "page not found")
        let created = try await client.callTool("create_page", arguments: ["title": "Plan", "props": ["a": 1]])
        #expect(created.text == "created Plan")
        #expect(created.structured?["props"]?["a"]?.intValue == 1)

        await #expect(throws: MCPError.rpc(code: -32602, message: "Unknown tool nope")) {
            _ = try await client.callTool("nope", arguments: [:])
        }
        await client.close()
        #expect(await client.isAlive == false)
    }

    @Test func timeoutSendsCancellation() async throws {
        let client = MCPClient(transport: StdioTransport(command: try FakeStdioServer.command()))
        try await client.start()
        await #expect(throws: MCPError.timeout("tools/call")) {
            _ = try await client.callTool("slow", arguments: [:], timeout: .milliseconds(300))
        }
        // The server saw notifications/cancelled for that request id (2: initialize was 1).
        let seen = try await client.callTool("cancelled", arguments: [:], timeout: .seconds(10))
        #expect(seen.text == "[2]")
        await client.close()
    }

    @Test func taskCancellationCancelsTheRequest() async throws {
        let client = MCPClient(transport: StdioTransport(command: try FakeStdioServer.command()))
        try await client.start()
        let task = Task { try await client.callTool("slow", arguments: [:], timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: MCPError.cancelled) { _ = try await task.value }
        await client.close()
    }

    @Test func serverRequestsAndNotifications() async throws {
        let client = MCPClient(transport: StdioTransport(command: try FakeStdioServer.command()))
        let notes = Mutex<[String]>([])
        await client.setNotificationHandler { method, _ in notes.withLock { $0.append(method) } }
        try await client.start()
        let pong = try await client.callTool("ask_ping", arguments: [:])
        #expect(pong.text == "pong {}")
        _ = try await client.callTool("notify", arguments: [:])
        try await Task.sleep(for: .milliseconds(100))
        #expect(notes.withLock { $0 }.contains("notifications/tools/list_changed"))
        await client.close()
    }

    @Test func processExitFailsPendingAndManagerReconnects() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-mcp-\(UUID().uuidString)")
        let store = dir.appendingPathComponent("connectors.json")
        let secrets = InMemorySecretStore()
        let manager = ConnectorManager(storeURL: store, secrets: secrets, oauth: MCPOAuth(openURL: { _ in }))
        let config = MCPServerConfig(id: "fake", name: "Fake", transport: .stdio(command: try FakeStdioServer.command()))
        let status = await manager.add(config, secrets: ConnectorSecrets(environment: ["FAKE_TOKEN": "s3cret-value"]))
        #expect(status.state == .connected)
        #expect(status.toolCount == 3)

        // Env secrets reach the process but never the config file.
        let env = try await manager.callTool(server: "fake", tool: "env", arguments: [:])
        #expect(env.text == "s3cret-value")
        let saved = try String(contentsOf: store, encoding: .utf8)
        #expect(!saved.contains("s3cret-value"))
        #expect(saved.contains("create_page"))
        #expect(secrets.keys == [ConnectorSecretKey.environment("fake")])

        // The process dies mid-call; the next call starts a new one.
        await #expect(throws: MCPError.self) { _ = try await manager.callTool(server: "fake", tool: "exit", arguments: [:]) }
        try await Task.sleep(for: .milliseconds(200))
        let again = try await manager.callTool(server: "fake", tool: "echo", arguments: ["text": "back"])
        #expect(again.text == "back")

        // A reloaded manager knows the tools without connecting.
        let reloaded = ConnectorManager(storeURL: store, secrets: secrets, oauth: MCPOAuth(openURL: { _ in }))
        #expect(await reloaded.servers().first?.tools.count == 3)
        #expect(await reloaded.statuses().first?.summary == "Ready, 3 tools")

        // Idle connections close (and reopen on demand).
        let quick = ConnectorManager(storeURL: store, secrets: secrets, oauth: MCPOAuth(openURL: { _ in }), idleTimeout: .milliseconds(300))
        _ = try await quick.callTool(server: "fake", tool: "echo", arguments: ["text": "x"])
        #expect(await quick.statuses().first?.state == .connected)
        try await Task.sleep(for: .milliseconds(700))
        #expect(await quick.statuses().first?.state == .idle)
        #expect(try await quick.callTool(server: "fake", tool: "echo", arguments: ["text": "y"]).text == "y")
        await quick.shutdown()

        await manager.remove("fake")
        #expect(secrets.keys.isEmpty)
        #expect(await manager.servers().isEmpty)
        await reloaded.shutdown()
    }
}

@Suite(.serialized)
struct MCPHTTPTests {
    @Test func streamableHTTPWithSessionAndSSEReplies() async throws {
        let fake = try await FakeMCPHTTP.start()
        defer { fake.server.stop() }
        let client = MCPClient(transport: StreamableHTTPTransport(url: URL(string: fake.url)!))
        let info = try await client.start()
        #expect(info.name == "fake-http")
        let tools = try await client.listTools()   // answered over SSE
        #expect(tools.map(\.name) == ["list_issues", "create_issue"])
        let r = try await client.callTool("create_issue", arguments: ["title": "Bug"])
        #expect(r.text == #"create_issue {"title":"Bug"}"#)
        // Every request after initialize carried the session id and protocol version.
        #expect(fake.state.withLock { $0.protocolHeaders }.allSatisfy { $0 == "2025-06-18" })
        await client.close()
    }

    @Test func expiredSessionReconnectsOnce() async throws {
        let fake = try await FakeMCPHTTP.start()
        defer { fake.server.stop() }
        let manager = ConnectorManager(storeURL: nil, secrets: InMemorySecretStore(), oauth: MCPOAuth(openURL: { _ in }))
        let status = await manager.add(MCPServerConfig(id: "fake", name: "Fake", transport: .http(url: fake.url, sseURL: nil)))
        #expect(status.state == .connected && status.toolCount == 2)
        fake.expireSessions()
        let r = try await manager.callTool(server: "fake", tool: "list_issues", arguments: ["state": "open"])
        #expect(r.text.hasPrefix("list_issues"))
        #expect(fake.log.filter { $0 == "POST /mcp" }.count >= 6)   // init, initialized, list, call(404), init, initialized, call
        await manager.shutdown()
    }

    @Test func legacySSEFallback() async throws {
        let fake = try await FakeMCPHTTP.start()
        defer { fake.server.stop() }
        let manager = ConnectorManager(storeURL: nil, secrets: InMemorySecretStore(), oauth: MCPOAuth(openURL: { _ in }))
        let url = fake.server.base + "/legacy"
        let status = await manager.add(MCPServerConfig(id: "old", name: "Old", transport: .http(url: url, sseURL: nil)))
        #expect(status.state == .connected)
        #expect(status.toolCount == 2)
        let r = try await manager.callTool(server: "old", tool: "list_issues", arguments: [:])
        #expect(r.text == "list_issues {}")
        #expect(fake.log.contains("POST /legacy") && fake.log.contains("GET /legacy"))
        await manager.shutdown()
    }

    @Test func oauthDynamicRegistrationPKCEAndRefresh() async throws {
        let fake = try await FakeMCPHTTP.start(requireAuth: true)
        defer { fake.server.stop() }
        let opened = Mutex<[URL]>([])
        // The "browser": follow the authorize URL; the fake server redirects to Omi's loopback listener.
        let oauth = MCPOAuth(openURL: { url in
            opened.withLock { $0.append(url) }
            Task.detached { _ = try? await URLSession.shared.data(from: url) }
        })
        let secrets = InMemorySecretStore()
        let manager = ConnectorManager(storeURL: nil, secrets: secrets, oauth: oauth)
        let config = MCPServerConfig(id: "lin", name: "Lin", transport: .http(url: fake.url, sseURL: nil),
                                     auth: .oauth(clientID: nil, port: nil, scope: nil))
        let status = await manager.add(config)
        #expect(status.state == .connected)
        #expect(status.toolCount == 2)

        let url = try #require(opened.withLock { $0.first })
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ n: String) -> String? { items.first { $0.name == n }?.value }
        #expect(q("code_challenge_method") == "S256")
        #expect(q("resource") == fake.url)
        #expect(q("scope") == "read write")
        #expect(q("redirect_uri")?.hasPrefix("http://127.0.0.1:") == true)
        #expect(fake.state.withLock { $0.tokenResources } == [fake.url])

        // Tokens live in the secret store, as one JSON item.
        #expect(secrets.keys == [ConnectorSecretKey.oauth("lin")])
        let stored = try #require(try secrets.get(ConnectorSecretKey.oauth("lin")))
        #expect(stored.contains("at-1") && stored.contains("rt-1"))

        // Server revokes the access token → 401 → refresh → retry succeeds without the browser.
        fake.revokeTokens()
        let r = try await manager.callTool(server: "lin", tool: "list_issues", arguments: [:])
        #expect(r.text == "list_issues {}")
        #expect(opened.withLock { $0.count } == 1)
        #expect(try secrets.get(ConnectorSecretKey.oauth("lin"))?.contains("at-2") == true)

        // Refresh token gone too → needs sign-in (no browser opened from a tool call).
        fake.revokeTokens()
        fake.state.withLock { $0.refreshTokens = [] }
        await #expect(throws: MCPError.needsSignIn) {
            _ = try await manager.callTool(server: "lin", tool: "list_issues", arguments: [:])
        }
        #expect(await manager.statuses().first?.state == .needsSignIn)
        #expect(opened.withLock { $0.count } == 1)
        await manager.shutdown()
    }

    @Test func bearerTokenIsSent() async throws {
        let fake = try await FakeMCPHTTP.start(requireAuth: true)
        defer { fake.server.stop() }
        fake.state.withLock { $0.validTokens = ["pat-123"] }
        let secrets = InMemorySecretStore()
        let manager = ConnectorManager(storeURL: nil, secrets: secrets, oauth: MCPOAuth(openURL: { _ in }))
        let status = await manager.add(MCPServerConfig(id: "gh", name: "GH", transport: .http(url: fake.url, sseURL: nil), auth: .bearer),
                                       secrets: ConnectorSecrets(bearer: "pat-123"))
        #expect(status.state == .connected)
        let wrong = await manager.add(MCPServerConfig(id: "gh2", name: "GH", transport: .http(url: fake.url, sseURL: nil), auth: .bearer),
                                      secrets: ConnectorSecrets(bearer: "nope"))
        #expect(wrong.state == .needsSignIn)
        await manager.shutdown()
    }

    @Test func plainHTTPIsRefusedExceptLoopback() async throws {
        let manager = ConnectorManager(storeURL: nil, secrets: InMemorySecretStore(), oauth: MCPOAuth(openURL: { _ in }))
        let s = await manager.add(MCPServerConfig(id: "x", name: "X", transport: .http(url: "http://example.com/mcp", sseURL: nil)))
        #expect(s.state == .error("Use an https:// address."))
    }
}

struct MCPUnitTests {
    @Test func challengeParsing() {
        let c = HTTPBits.challenge(#"Bearer realm="OAuth", resource_metadata="https://mcp.notion.com/.well-known/oauth-protected-resource/mcp", scope="read write""#)
        #expect(c.resourceMetadata == "https://mcp.notion.com/.well-known/oauth-protected-resource/mcp")
        #expect(c.scope == "read write")
        #expect(HTTPBits.challenge(nil).resourceMetadata == nil)
    }

    @Test func messageParsing() {
        guard case .response(let id, .success(let r))? = RPCMessage(["jsonrpc": "2.0", "id": 7, "result": ["x": 1]]) else {
            Issue.record("not a response"); return
        }
        #expect(id == "7" && r["x"]?.intValue == 1)
        guard case .response(_, .failure(let e))? = RPCMessage(["jsonrpc": "2.0", "id": "a", "error": ["code": -32601, "message": "nope"]]) else {
            Issue.record("not an error"); return
        }
        #expect(e == .rpc(code: -32601, message: "nope"))
        guard case .notification("notifications/progress", _)? = RPCMessage(["jsonrpc": "2.0", "method": "notifications/progress"]) else {
            Issue.record("not a notification"); return
        }
        #expect(RPCMessage.split([["a": 1], ["b": 2]]).count == 2)
    }

    @Test func slugs() {
        #expect(ConnectorManager.slug("Google Drive") == "google_drive")
        #expect(ConnectorManager.slug("  My  Server!! ") == "my_server")
        #expect(ConnectorManager.slug("123") == "mcp_123")
        #expect(ConnectorManager.slug("नोट") == "mcp")
    }

    @Test func presetsAreHTTPSAndUnique() {
        let ids = MCPPresets.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        for p in MCPPresets.all {
            #expect(p.url.hasPrefix("https://"))
            #expect(!p.keywords.isEmpty)
            #expect(![p.name, p.summary].joined().contains("—") && ![p.name, p.summary].joined().contains("–"))
        }
        #expect(MCPPresets.notion.config().auth == .oauth(clientID: nil, port: nil, scope: nil))
        #expect(MCPPresets.github.config().auth == .bearer)
        #expect(MCPPresets.slack.config(clientID: "123.456").auth == .oauth(clientID: "123.456", port: 47823, scope: nil))
    }

    @Test func toolResultFlattensContent() {
        let r = MCPToolResult([
            "content": [["type": "text", "text": "a"], ["type": "image", "mimeType": "image/png", "data": "xx"],
                        ["type": "resource_link", "uri": "file:///x", "name": "x"]],
            "isError": false,
        ])
        #expect(r.text == "a\n[image image/png]\n[link x file:///x]")
    }
}
