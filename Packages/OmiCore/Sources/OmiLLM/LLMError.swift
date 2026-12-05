import Foundation
import OmiFoundation

/// Internal error taxonomy for the LLM layer. `LLMClient` surfaces these as `OmiError` (`omiError`).
public enum LLMError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum TimeoutKind: String, Sendable { case connect, firstToken, idle }

    /// Non-2xx HTTP response. `message` is the provider's error text (may echo request content — log private).
    case http(status: Int, message: String?, retryAfter: Duration?)
    /// An `error` / `response.failed` event inside a 200 stream.
    case streamError(code: String?, message: String?)
    case transport(code: Int, message: String)
    case offline
    case timeout(TimeoutKind)
    case decoding(String)
    /// The stream ended before the provider's completion event.
    case truncated
    case missingCredentials(ProviderID)
    case noProvider(ProviderID)
    /// Every candidate's circuit is open.
    case allProvidersUnavailable
    case cancelled

    public var description: String {
        switch self {
        case .http(let status, _, _): return "LLMError.http(\(status))"
        case .streamError(let code, _): return "LLMError.streamError(\(code ?? "-"))"
        case .transport(let code, _): return "LLMError.transport(\(code))"
        case .offline: return "LLMError.offline"
        case .timeout(let kind): return "LLMError.timeout(\(kind.rawValue))"
        case .decoding: return "LLMError.decoding"
        case .truncated: return "LLMError.truncated"
        case .missingCredentials(let p): return "LLMError.missingCredentials(\(p))"
        case .noProvider(let p): return "LLMError.noProvider(\(p))"
        case .allProvidersUnavailable: return "LLMError.allProvidersUnavailable"
        case .cancelled: return "LLMError.cancelled"
        }
    }

    /// Developer detail (provider message); never log publicly.
    public var detail: String? {
        switch self {
        case .http(_, let message, _): return message
        case .streamError(_, let message): return message
        case .transport(_, let message): return message
        case .decoding(let message): return message
        default: return nil
        }
    }

    private var streamCodeLooksTransient: Bool {
        guard case .streamError(let code, let message) = self else { return false }
        let text = ((code ?? "") + " " + (message ?? "")).lowercased()
        return ["rate_limit", "rate limit", "server_error", "overloaded", "unavailable", "internal", "timeout", "429",
            "503", "500"].contains { text.contains($0) }
    }

    /// The Nument proxy's error code (`daily_limit`, `global_budget`, `revoked`), carried as a `[code]` prefix.
    public var proxyCode: String? {
        guard case .http(_, let message?, _) = self, message.hasPrefix("["), let end = message.firstIndex(of: "]") else { return nil }
        return String(message[message.index(after: message.startIndex)..<end])
    }

    /// Worth trying the same provider again (after backoff).
    public var isRetryable: Bool {
        switch self {
        case .http(let status, _, _):
            if ["global_budget", "daily_limit", "monthly_limit", "premium_required"].contains(proxyCode ?? "") { return false }
            return [408, 409, 429, 500, 502, 503, 504].contains(status) || status >= 520
        case .streamError: return streamCodeLooksTransient
        case .transport, .timeout, .truncated: return true
        case .offline, .decoding, .missingCredentials, .noProvider, .allProvidersUnavailable, .cancelled: return false
        }
    }

    /// Counts toward the provider's circuit breaker (health failures, not bad requests).
    public var countsTowardCircuit: Bool {
        switch self {
        case .http(let status, _, _): return (status == 429 || status >= 500) && proxyCode != "global_budget"
        case .streamError: return streamCodeLooksTransient
        case .transport, .timeout, .truncated: return true
        default: return false
        }
    }

    public var retryAfter: Duration? {
        if case .http(_, _, let retryAfter) = self { return retryAfter }
        return nil
    }

    public var isRateLimit: Bool {
        if case .http(429, _, _) = self { return true }
        if case .streamError(let code, let message) = self {
            let text = ((code ?? "") + (message ?? "")).lowercased()
            return text.contains("rate") || text.contains("429")
        }
        return false
    }

    /// Value for `llm_call.status`.
    public var statusLabel: String {
        switch self {
        case .http(let status, _, _):
            if status == 401 || status == 403 { return "auth" }
            if status == 429 { return "rate_limited" }
            return "http_\(status)"
        case .streamError: return isRateLimit ? "rate_limited" : "stream_error"
        case .transport: return "network"
        case .offline: return "offline"
        case .timeout(let kind): return "timeout_\(kind.rawValue)"
        case .decoding: return "decoding"
        case .truncated: return "truncated"
        case .missingCredentials: return "auth"
        case .noProvider: return "no_provider"
        case .allProvidersUnavailable: return "circuit_open"
        case .cancelled: return "cancelled"
        }
    }

    /// The user-facing error (Appendix F).
    public var omiError: OmiError {
        let code: OmiError.Code
        if ProcessInfo.processInfo.environment["OMI_DUMP_CALLS"] == "1" {
            FileHandle.standardError.write(Data("LLMERR \(self) \(String(describing: detail).prefix(400))\n".utf8))
        }
        switch self {
        case .http(let status, _, _):
            if proxyCode == "premium_required" {
                code = .premiumRequired         // Nument: the plan doesn't include this
            } else if proxyCode == "monthly_limit" {
                code = .monthlyLimitReached
            } else if status == 402 || proxyCode == "daily_limit" {
                code = .dailyLimitReached       // Nument: today's allowance is used up
            } else if proxyCode == "global_budget" {
                code = .numentAtCapacity
            } else if status == 401 || status == 403 {
                code = .accessEnded             // Nument: revoked tester or invalid device token
            } else if status == 429 || status >= 500 {
                code = .llmRateLimited
            } else if status == 400 || status == 404 || status == 405 {
                code = .providerMisconfigured   // wrong base URL or model name: say so instead of "That didn't work"
            } else {
                code = .internalError
            }
        case .streamError: code = isRateLimit || streamCodeLooksTransient ? .llmRateLimited : .internalError
        case .transport: code = .llmTimeout
        case .offline: code = .offline
        case .timeout: code = .llmTimeout
        case .truncated: code = .llmTimeout
        case .missingCredentials: code = .llmAuthFailed
        case .allProvidersUnavailable: code = .llmRateLimited
        case .noProvider: code = .providerNotSet
        case .decoding: code = .providerMisconfigured
        case .cancelled: code = .internalError
        }
        return OmiError(code, underlying: description + (detail.map { ": " + $0 } ?? ""))
    }

    /// Maps any error into `LLMError`.
    public static func wrap(_ error: any Error) -> LLMError {
        if let e = error as? LLMError { return e }
        if error is CancellationError { return .cancelled }
        if let url = error as? URLError {
            switch url.code {
            case .cancelled: return .cancelled
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .offline
            case .timedOut: return .timeout(.connect)
            default: return .transport(code: url.code.rawValue, message: scrub(url.localizedDescription))
            }
        }
        return .transport(code: -1, message: scrub(String(describing: error)))
    }

    /// Removes `key=…` query values (Gemini auth) from text that might embed a request URL.
    static func scrub(_ text: String) -> String {
        text.replacingOccurrences(of: "([?&]key=)[^&\\s\"']+", with: "$1<redacted>", options: .regularExpression)
    }

    // MARK: HTTP error parsing

    /// Builds an `.http` error from a failed response: extracts the provider message and `Retry-After`.
    static func fromHTTP(status: Int, headers: [String: String], body: Data, now: Date) -> LLMError {
        var message = extractMessage(body)
        if let code = extractCode(body) { message = "[\(code)] " + (message ?? "") }
        return .http(status: status, message: message, retryAfter: parseRetryAfter(headers, now: now))
    }

    /// The Nument proxy's machine code: `{"error":{"code":"daily_limit"}}`, `{"code":"…"}` or `{"error":"daily_limit"}`.
    static func extractCode(_ body: Data) -> String? {
        guard !body.isEmpty, let value = try? JSONValue.parse(body) else { return nil }
        let raw = value["error"]?["code"]?.stringValue ?? value["code"]?.stringValue ?? value["error"]?.stringValue
        guard let raw, ["daily_limit", "monthly_limit", "premium_required", "global_budget", "revoked", "invalid_token", "not_invited"].contains(raw) else { return nil }
        return raw
    }

    /// `{"error":{"message":…}}` (OpenAI/LiteLLM), `{"error":{"code":…,"message":…}}` (Gemini), or a list of those.
    static func extractMessage(_ body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        var value = try? JSONValue.parse(body)
        if let first = value?[0] { value = first }
        let message = value?["error"]?["message"]?.stringValue ?? value?["error"]?.stringValue
            ?? value?["message"]?.stringValue ?? String(decoding: body.prefix(500), as: UTF8.self)
        return String(message.prefix(500))
    }

    /// `retry-after-ms`, `retry-after` (seconds or HTTP date). Header keys must be lower-cased.
    public static func parseRetryAfter(_ headers: [String: String], now: Date) -> Duration? {
        if let ms = headers["retry-after-ms"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), ms >= 0 {
            return .milliseconds(Int64(ms))
        }
        guard let raw = headers["retry-after"]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return nil
        }
        if let seconds = Double(raw), seconds >= 0 { return .milliseconds(Int64(seconds * 1000)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            let delta = max(0, date.timeIntervalSince(now))
            return .milliseconds(Int64(delta * 1000))
        }
        return nil
    }
}

/// Thrown when a call would exceed the per-task or daily cap and the owner has not approved it (Step 11.7).
/// The agent asks "This one might cost about ₹8. Go ahead?" and retries with `costApproved = true`.
public struct LLMCostApprovalRequired: Error, Sendable, Equatable {
    public let estimateINR: Double
    public init(estimateINR: Double) { self.estimateINR = estimateINR }
}
