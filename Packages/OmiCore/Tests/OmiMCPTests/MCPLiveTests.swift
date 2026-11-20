import Foundation
import OmiLLM
import Testing

@testable import OmiMCP

/// Checks the hosted presets up to the browser step: 401 challenge, discovery, dynamic client registration and the
/// authorize page. Never signs in to any account. Skipped unless OMI_MCP_LIVE=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMI_MCP_LIVE"] == "1", "set OMI_MCP_LIVE=1"), .serialized)
struct MCPLiveTests {
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    @Test(arguments: MCPPresets.all)
    func presetUpToTheBrowser(_ preset: MCPPreset) async throws {
        let url = try #require(URL(string: preset.url))
        let client = MCPClient(transport: StreamableHTTPTransport(url: url))
        var challenge: (String?, String?) = (nil, nil)
        do {
            try await client.start()
            Issue.record("\(preset.id): expected 401")
        } catch MCPError.unauthorized(let meta, let scope) {
            challenge = (meta, scope)
        }
        #expect(challenge.0 != nil, "\(preset.id): no resource_metadata in WWW-Authenticate")
        let oauth = MCPOAuth(openURL: { _ in })
        let info = try await oauth.discover(serverURL: url, resourceMetadata: challenge.0, challengeScope: challenge.1)
        print("[live] \(preset.id): authorize=\(info.authorizationEndpoint) register=\(info.registrationEndpoint ?? "none") scope=\(info.scope ?? "-")")
        switch preset.setup {
        case .oneClick:
            let redirect = "http://127.0.0.1:47999/callback"
            let client = try await oauth.register(info, redirect: redirect, name: "Omi (test)")
            #expect(!client.clientID.isEmpty)
            var c = try #require(URLComponents(string: info.authorizationEndpoint))
            c.queryItems = (c.queryItems ?? []) + [
                .init(name: "response_type", value: "code"), .init(name: "client_id", value: client.clientID),
                .init(name: "redirect_uri", value: redirect), .init(name: "code_challenge", value: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"),
                .init(name: "code_challenge_method", value: "S256"), .init(name: "state", value: "x"),
                .init(name: "resource", value: info.resource),
            ] + (info.scope.map { [.init(name: "scope", value: $0)] } ?? [])
            let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
            let (_, response) = try await session.data(from: try #require(c.url))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") ?? ""
            print("[live] \(preset.id): authorize → HTTP \(status) \(location.prefix(90))")
            #expect([200, 302, 303].contains(status))
            #expect(!location.hasPrefix(redirect), "\(preset.id): authorize bounced straight back (error)")
        case .token, .appCredentials:
            #expect(info.registrationEndpoint == nil, "\(preset.id) now supports registration; make it one-click")
        }
    }
}
