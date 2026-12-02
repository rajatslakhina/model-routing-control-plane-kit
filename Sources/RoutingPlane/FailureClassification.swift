import Foundation

/// An HTTP error from the model API, as your networking layer reports it.
public struct UpstreamError: Error, Sendable, Equatable {
    public let statusCode: Int
    /// The API's error type, for example Anthropic's `error.type` (`not_found_error`, `overloaded_error`).
    public let errorType: String?
    public let message: String?
    /// The parsed `Retry-After` header, in seconds.
    public let retryAfter: TimeInterval?

    public init(statusCode: Int, errorType: String? = nil, message: String? = nil, retryAfter: TimeInterval? = nil) {
        self.statusCode = statusCode
        self.errorType = errorType
        self.message = message
        self.retryAfter = retryAfter
    }
}

/// What a failure means for routing.
public enum FailureKind: Sendable, Equatable {
    /// The model is gone (retired or unknown). Every binding that uses it is skipped for the
    /// rest of the process, whatever the routing table says.
    case modelUnavailable
    /// The request was refused (400-class). It may be the caller's request or this binding's
    /// parameters; the router tries the next candidate and lets the outcome decide (see ``ModelRouter``).
    case requestRejected
    /// Worth retrying later: rate limits, overload, 5xx, timeouts, connectivity.
    case transient(retryAfter: TimeInterval?)
    /// No other model will do better (bad credentials, say). The router stops and rethrows.
    case fatal
    /// The caller cancelled. The router stops and rethrows.
    case cancelled
}

public protocol FailureClassifying: Sendable {
    func classify(_ error: any Error) -> FailureKind
}

/// The default mapping for Anthropic-style HTTP errors.
///
/// These are assumptions about the API's behaviour, written down in one place so they can be
/// checked and changed: verify them against the error responses your API version actually returns.
///
/// | Response | Kind |
/// |---|---|
/// | 404 with type `not_found_error` | `modelUnavailable` |
/// | 401, 403 | `fatal` |
/// | 408, 409, 429, any 5xx (including 529 overloaded) | `transient` (honours `Retry-After`) |
/// | any other 4xx | `requestRejected` |
/// | `URLError` (except cancellation), unknown errors | `transient` |
public struct DefaultFailureClassifier: FailureClassifying {
    public init() {}

    public func classify(_ error: any Error) -> FailureKind {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? .cancelled : .transient(retryAfter: nil)
        }
        guard let upstream = error as? UpstreamError else { return .transient(retryAfter: nil) }
        switch upstream.statusCode {
        case 404 where upstream.errorType == "not_found_error":
            return .modelUnavailable
        case 401, 403:
            return .fatal
        case 408, 409, 429, 500...599:
            return .transient(retryAfter: upstream.retryAfter)
        case 400...499:
            return .requestRejected
        default:
            return .transient(retryAfter: upstream.retryAfter)
        }
    }
}
