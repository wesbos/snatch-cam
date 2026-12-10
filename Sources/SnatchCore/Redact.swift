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
            case .cancelled(let s): return SnatchError.cancelled(text(s, secrets: secrets))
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

// MARK: - Telemetry

extension Redact {
    static let personalPatterns: [(NSRegularExpression, String)] = [
        (#"/Users/[^/\s"']+"#, "/Users/[user]"),
        (#"/Volumes/[^/\n"']+"#, "/Volumes/[volume]"),
        // "Jane's AirPods", "Sam’s iPhone Microphone": a device named after its owner, listed or not.
        (#"[\p{L}\p{N}][\p{L}\p{N} .-]{0,30}[’']s (AirPods|iPhone|iPad|MacBook|Mac|iMac|Beats|Studio Display|HomePod)( (Pro|Max|Air|Mini|Studio|Microphone|Camera|\d+))*"#, "[device]"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// Text for an error report: no keys (`text`), no home folder or volume names, no user name, and none of the
    /// given names (devices, the computer), each replaced by its placeholder ("[camera]", "[microphone]", …).
    /// `sendDefaultPii = false` covers none of this: it is all in message text.
    public static func personal(_ s: String, names: [(name: String, placeholder: String)] = [],
                                home: String = NSHomeDirectory(), user: String = NSUserName(), fullName: String = NSFullUserName(),
                                secrets: [String]? = nil) -> String {
        var out = text(s, secrets: secrets)
        if home.count > 1 { out = out.replacingOccurrences(of: home, with: "~") }
        // Longest first ("MacBook Pro Microphone" before "MacBook Pro"). Names under 4 letters would shred ordinary words.
        for n in names.filter({ $0.name.count >= 4 }).sorted(by: { $0.name.count > $1.name.count }) {
            out = out.replacingOccurrences(of: n.name, with: n.placeholder, options: .caseInsensitive)
        }
        for (re, template) in personalPatterns {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        // The account's names as whole words only ("wes" must not eat "lowest").
        for n in [fullName, user] where n.count >= 3 {
            let re = try? NSRegularExpression(pattern: "(?i)(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: n) + "(?![\\p{L}\\p{N}])")
            out = re?.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "[user]") ?? out
        }
        return out
    }
}

/// Where error reports go and whether they go at all, decided apart from the SDK so it can be tested.
public enum TelemetryConfig {
    /// UserDefaults key of the Settings switch (true = send nothing).
    public static let disabledKey = "telemetryDisabled"
    public static let localDSN = "http://local@localhost:8969/0"
    public static let localSpotlight = "http://localhost:8969/stream"

    public struct Resolved: Equatable, Sendable {
        public var dsn: String
        /// A Sentry project (a DSN was built in or set); false: Sentry Local on this Mac only.
        public var hosted: Bool
        public var spotlight: Bool
        public var spotlightURL: String
    }

    static func clean(_ s: String?) -> String? {
        s.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func isLoopback(_ url: String) -> Bool {
        guard let host = URLComponents(string: url)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    /// nil: report nothing (the user switched it off). An empty or blank SENTRY_DSN is "not set", not "no DSN":
    /// it must not silently turn every report off. SENTRY_SPOTLIGHT is honoured only for this Mac (a loopback
    /// host): a build without a DSN promises that nothing leaves the machine, whatever the environment says.
    public static func resolve(env: [String: String], builtInDSN: String?, disabled: Bool) -> Resolved? {
        if disabled { return nil }
        let hosted = clean(env["SENTRY_DSN"]) ?? clean(builtInDSN)
        let spotlight = clean(env["SENTRY_SPOTLIGHT"]).flatMap { isLoopback($0) ? $0 : nil }
        return Resolved(dsn: hosted ?? localDSN, hosted: hosted != nil, spotlight: hosted == nil || spotlight != nil,
                        spotlightURL: spotlight ?? localSpotlight)
    }

    /// Errors that are the app working as intended (a name already taken, a missing key, a permission not yet
    /// given, nothing to record): shown to the user, not reported.
    public static func isExpected(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let e = error as? SnatchError else { return false }
        switch e {
        case .notFound, .permission, .cancelled: return true
        case .capture(let s):
            return ["already exists", "already recording", "not recording", "no sources", "base URL", "is in use by", "already queued", "being transcribed"].contains { s.contains($0) }
        case .writer: return false
        }
    }
}
