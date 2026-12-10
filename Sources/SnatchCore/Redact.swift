import Foundation

/// Takes secrets out of text that leaves the provider code: error strings stored in the library (takes.pipeline),
/// shown in the app, returned over MCP, printed by the CLI or sent as telemetry.
public enum Redact {
    public static let placeholder = "[redacted]"

    static let patterns: [(NSRegularExpression, String)] = [
        // A URL's query can carry a key (Google's ?key=…) and NSError dumps print the whole failing URL: drop the query.
        (#"(https?://[^\s"'<>?#]+)\?[^\s"'<>,})]*"#, "$1"),
        // key=value pairs and auth headers quoted back by a server or a proxy.
        (#"(?i)\b(api[_-]?key|key|access[_-]?token|token|secret|password)=[^&\s"'<>,})]+"#, "$1=[redacted]"),
        (#"(?i)\b(authorization|x-api-key|xi-api-key|x-goog-api-key)("?\s*[:=]\s*"?)(Bearer\s+|Token\s+)?[^\s"',}]+"#, "$1$2[redacted]"),
        (#"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}"#, "Bearer [redacted]"),
        // Key shapes of the providers here (OpenAI/Anthropic sk-…, xAI xai-…, Groq gsk_…, Google AIza…), wherever they turn up.
        (#"\b(sk-|xai-|gsk_|AIza)[A-Za-z0-9_-]{16,}"#, "[redacted]"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// `s` without the given secrets (default: every key this process has loaded) and without anything key-shaped.
    public static func text(_ s: String, secrets: [String]? = nil) -> String {
        var out = s
        // Longest first, so a key that contains another is replaced whole. Very short values would shred ordinary text.
        for k in (secrets ?? Credentials.loadedSecrets).filter({ $0.count >= 6 }).sorted(by: { $0.count > $1.count }) {
            out = out.replacingOccurrences(of: k, with: placeholder)
            if let enc = k.addingPercentEncoding(withAllowedCharacters: .alphanumerics), enc != k { out = out.replacingOccurrences(of: enc, with: placeholder) }
        }
        for (re, template) in patterns {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        return out
    }

    /// An error as text that is safe to store and show. "\(error)" on an NSError (URLSession's included) prints its
    /// userInfo, failing URL and all; those give their localizedDescription instead.
    public static func describe(_ error: Error, secrets: [String]? = nil) -> String {
        if error is CancellationError { return "cancelled" }
        var s = "\(error)"
        if s.contains("Error Domain=") || s.contains("UserInfo=") || type(of: error) is AnyClass {
            let ns = error as NSError
            s = "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
        }
        return text(s, secrets: secrets)
    }

    /// The same error with scrubbed text, for rethrowing to callers that print "\(error)" (MCP results, the CLI).
    public static func sanitized(_ error: Error, secrets: [String]? = nil) -> Error {
        if error is CancellationError { return error }
        if let e = error as? SnatchError {
            switch e {
            case .writer(let s): return SnatchError.writer(text(s, secrets: secrets))
            case .capture(let s): return SnatchError.capture(text(s, secrets: secrets))
            case .notFound(let s): return SnatchError.notFound(text(s, secrets: secrets))
            case .permission(let s): return SnatchError.permission(text(s, secrets: secrets))
            }
        }
        return Scrubbed(description: describe(error, secrets: secrets))
    }

    struct Scrubbed: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }
}
