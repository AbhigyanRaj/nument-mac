import Foundation
import OmiFoundation
import OmiSecrets

/// Response status + lower-cased headers.
public struct HTTPResponseHead: Sendable, Equatable {
    public let status: Int
    public let headers: [String: String]

    public init(status: Int, headers: [String: String] = [:]) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    public var isSuccess: Bool { (200..<300).contains(status) }
}

/// A streamed HTTP response: one `.head`, then body chunks.
public enum HTTPStreamPart: Sendable, Equatable {
    case head(HTTPResponseHead)
    case body(Data)
}

/// The network seam. `URLSessionTransport` in the app; scripted fakes in tests.
public protocol HTTPTransport: Sendable {
    func stream(_ request: URLRequest) -> AsyncThrowingStream<HTTPStreamPart, any Error>
    func data(_ request: URLRequest) async throws -> (HTTPResponseHead, Data)
}

/// One shared `URLSession` for all LLM traffic (Step 11.5): HTTP/2 over TLS, 4 connections per host, no cache.
public final class URLSessionTransport: HTTPTransport {
    public let session: URLSession

    /// Stream idle timeout (also bounds connection setup, which URLSession does not time separately).
    public static func makeConfiguration(idleTimeout: Duration = .seconds(20)) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 4
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = idleTimeout.timeInterval
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return config
    }

    public init(configuration: URLSessionConfiguration = URLSessionTransport.makeConfiguration()) {
        session = URLSession(configuration: configuration)
    }

    public init(session: URLSession) {
        self.session = session
    }

    public func stream(_ request: URLRequest) -> AsyncThrowingStream<HTTPStreamPart, any Error> {
        let session = session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let http = response as? HTTPURLResponse
                    var headers: [String: String] = [:]
                    for (k, v) in http?.allHeaderFields ?? [:] {
                        if let k = k as? String, let v = v as? String { headers[k] = v }
                    }
                    continuation.yield(.head(HTTPResponseHead(status: http?.statusCode ?? 0, headers: headers)))
                    var buffer = Data()
                    buffer.reserveCapacity(4096)
                    for try await byte in bytes {
                        buffer.append(byte)
                        // Flush at line ends so SSE events reach the parser without delay.
                        if byte == 0x0A || buffer.count >= 16_384 {
                            continuation.yield(.body(buffer))
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(.body(buffer)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func data(_ request: URLRequest) async throws -> (HTTPResponseHead, Data) {
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (k, v) in http?.allHeaderFields ?? [:] {
            if let k = k as? String, let v = v as? String { headers[k] = v }
        }
        return (HTTPResponseHead(status: http?.statusCode ?? 0, headers: headers), data)
    }
}

/// Where a provider lives and how to get its key. The key is read from the `SecretStore` per request
/// and never logged.
public struct ProviderEndpoint: Sendable {
    public let baseURL: URL
    public let secretKey: String
    private let secrets: any SecretStore
    /// Managed (Nument proxy): every request names its job in `x-nument-job` and also carries the device token
    /// as a Bearer header (Gemini requests too).
    public let managed: Bool

    public init(baseURL: URL, secrets: any SecretStore, secretKey: String, managed: Bool = false) {
        self.baseURL = baseURL
        self.secrets = secrets
        self.secretKey = secretKey
        self.managed = managed
    }

    /// Extra headers for a request made for `job` (empty unless managed).
    func extraHeaders(job: Job?, key: String) -> [String: String] {
        guard managed else { return [:] }
        var h = ["Authorization": "Bearer \(key)"]
        if let job { h["x-nument-job"] = job.rawValue }
        return h
    }

    func apiKey(for provider: ProviderID) throws -> String {
        guard let key = try? secrets.get(secretKey), !key.isEmpty else {
            throw LLMError.missingCredentials(provider)
        }
        return key
    }

    /// `base` + `path` (path starts with `/`, may include a query).
    func url(_ path: String) throws -> URL {
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + path) else { throw LLMError.decoding("bad URL path") }
        return url
    }
}

/// Feeds an HTTP stream through the SSE parser and a provider decoder.
protocol StreamDecoder: Sendable {
    mutating func consume(_ event: SSEEvent) throws -> [LLMEvent]
    mutating func finish() throws -> [LLMEvent]
}

enum ProviderStreaming {
    static func run<D: StreamDecoder>(
        transport: any HTTPTransport, decoder: D, makeRequest: @escaping @Sendable () throws -> URLRequest
    ) -> AsyncThrowingStream<LLMEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var decoder = decoder
                do {
                    let request = try makeRequest()
                    var parser = SSEParser()
                    var head: HTTPResponseHead?
                    var errorBody = Data()
                    for try await part in transport.stream(request) {
                        switch part {
                        case .head(let h):
                            head = h
                        case .body(let chunk):
                            guard let h = head else { throw LLMError.decoding("body before head") }
                            if h.isSuccess {
                                for event in parser.feed(chunk) {
                                    for out in try decoder.consume(event) { continuation.yield(out) }
                                }
                            } else if errorBody.count < 65_536 {
                                errorBody.append(chunk)
                            }
                        }
                    }
                    try Task.checkCancellation()
                    guard let h = head else { throw LLMError.truncated }
                    guard h.isSuccess else {
                        throw LLMError.fromHTTP(status: h.status, headers: h.headers, body: errorBody, now: Date())
                    }
                    for event in parser.finish() {
                        for out in try decoder.consume(event) { continuation.yield(out) }
                    }
                    for out in try decoder.finish() { continuation.yield(out) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: LLMError.wrap(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// GET returning JSON; maps non-2xx to `LLMError.http`.
    static func getJSON(transport: any HTTPTransport, request: URLRequest) async throws -> JSONValue {
        let (head, data): (HTTPResponseHead, Data)
        do {
            (head, data) = try await transport.data(request)
        } catch {
            throw LLMError.wrap(error)
        }
        guard head.isSuccess else {
            throw LLMError.fromHTTP(status: head.status, headers: head.headers, body: data, now: Date())
        }
        do {
            return try JSONValue.parse(data)
        } catch {
            throw LLMError.decoding("models list is not JSON")
        }
    }

    static func jsonRequest(url: URL, body: JSONValue, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body.serializedData()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        return request
    }
}

/// Maps dotted tool names (`files.move`) to wire-safe names (`files__move`) and back.
/// OpenAI function names must match `^[a-zA-Z0-9_-]{1,64}$`.
public enum ToolNameCodec {
    public static func wire(_ name: String) -> String {
        name.replacingOccurrences(of: ".", with: "__")
    }

    public static func table(for tools: [ToolSpec]) -> [String: String] {
        Dictionary(tools.map { (wire($0.name), $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    public static func decode(_ wire: String, table: [String: String]) -> String {
        table[wire] ?? wire.replacingOccurrences(of: "__", with: ".")
    }
}
