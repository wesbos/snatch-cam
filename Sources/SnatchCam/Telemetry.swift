import Foundation
import Sentry
import SnatchCore

/// Crash and error reporting. Builds made with a DSN (scripts/build-app.sh writes it into Info.plist) report to
/// that Sentry project; others report only to Sentry Local (`sentry local serve`, localhost:8969) and nothing
/// leaves the machine. SENTRY_DSN in the environment overrides both. Settings › Privacy switches all of it off.
enum Telemetry {
    static var enabled: Bool { !UserDefaults.standard.bool(forKey: TelemetryConfig.disabledKey) }
    static var config: TelemetryConfig.Resolved? {
        TelemetryConfig.resolve(env: ProcessInfo.processInfo.environment, builtInDSN: Bundle.main.infoDictionary?["SentryDSN"] as? String, disabled: !enabled)
    }

    /// The Settings switch. Takes effect at once, both ways.
    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(!on, forKey: TelemetryConfig.disabledKey)
        if on { start() } else { SentrySDK.close() }
    }

    /// Does nothing when the user has switched reporting off.
    static func start() {
        guard let c = config else { return }
        let env = ProcessInfo.processInfo.environment
        refreshNames()
        SentrySDK.start { o in
            // The SDK stays off without a DSN; the local placeholder points at the local receiver.
            o.dsn = c.dsn
            // Local copies of events for `sentry local serve` (harmless when it isn't running).
            o.enableSpotlight = c.spotlight
            o.spotlightUrl = c.spotlightURL
            let info = Bundle.main.infoDictionary
            o.releaseName = "snatch-cam@" + ((info?["CFBundleShortVersionString"] as? String) ?? "dev") + ((info?["CFBundleVersion"] as? String).map { "+\($0)" } ?? "")
            o.environment = c.hosted ? "production" : "local"
            o.debug = env["SENTRY_DEBUG"] != nil
            o.sendDefaultPii = false
            o.tracesSampleRate = 0
            o.enableAppHangTracking = true
            // Off: breadcrumbs record the URL (query included) of every provider request, and failed-request
            // capture reports 5xx responses from them, a self-hosted custom endpoint included.
            o.enableNetworkBreadcrumbs = false
            o.enableCaptureFailedRequests = false
            o.enableNetworkTracking = false
            // Everything that is text goes through the scrubber, whoever captured it (this file, the SDK's own
            // integrations, a crash): home paths, device names and keys stay on this Mac.
            o.beforeBreadcrumb = { crumb in
                crumb.message = crumb.message.map { scrub($0) as String }
                crumb.data = crumb.data.map { scrub($0 as Any) } as? [String: Any]
                return crumb
            }
            o.beforeSend = { event in
                event.serverName = nil  // the computer's name ("Janes-MacBook-Pro")
                event.user = nil
                if let m = event.message { event.message = SentryMessage(formatted: scrub(m.formatted)) }
                for e in event.exceptions ?? [] { if let v = e.value as String? { e.value = scrub(v) } }
                event.extra = event.extra.map { scrub($0 as Any) } as? [String: Any]
                for crumb in event.breadcrumbs ?? [] { crumb.message = crumb.message.map { scrub($0) as String } }
                return event
            }
        }
    }

    // Device names of this Mac, by kind, for the scrubber. Refreshed off the main thread: listing devices takes a moment.
    private static let names = Locked<[(name: String, placeholder: String)]>([])

    private static func refreshNames() {
        DispatchQueue.global(qos: .utility).async {
            var list = SourceCatalog.all().map { (name: $0.name, placeholder: "[\($0.kind.rawValue)]") }
            if let host = Host.current().localizedName { list.append((host, "[computer]")) }
            names.mutate { $0 = list }
        }
    }

    static func scrub(_ s: String) -> String { Redact.personal(s, names: names.value) }

    /// Strings anywhere inside an extras or breadcrumb value.
    static func scrub(_ v: Any) -> Any {
        switch v {
        case let s as String: return scrub(s) as String
        case let a as [Any]: return a.map { scrub($0) as Any }
        case let d as [String: Any]: return d.mapValues { scrub($0) as Any }
        default: return v
        }
    }

    /// An error the user saw in the message bar. Expected ones (a name already taken, a missing key or permission)
    /// are not reported.
    static func capture(_ error: Error, _ context: String) {
        if TelemetryConfig.isExpected(error) { return }
        refreshNames()  // a device plugged in since launch
        // Swift errors otherwise arrive as only "SnatchError 2": send the readable (scrubbed) text as the message.
        let ns = error as NSError
        let text = scrub(Redact.describe(error))
        let event = Event(level: .error)
        event.message = SentryMessage(formatted: text)
        event.tags = ["where": context, "error.type": String(describing: type(of: error)),
                      "error.code": "\(ns.domain) \(ns.code)"]
        event.exceptions = [Exception(value: text, type: String(describing: type(of: error)))]
        SentrySDK.capture(event: event)
    }

    static func capture(message: String, problems: [String] = [], _ context: String) {
        refreshNames()
        SentrySDK.capture(message: scrub(message)) { scope in
            scope.setTag(value: context, key: "where")
            if !problems.isEmpty { scope.setExtra(value: problems.map { scrub($0) as String }, key: "problems") }
        }
    }
}
