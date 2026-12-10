import Foundation
import Sentry

/// Crash and error reporting. Builds made with a DSN (scripts/build-app.sh reads SENTRY_DSN or .sentry-dsn into
/// Info.plist) report to that Sentry project; others report only to Sentry Local (`sentry local serve`,
/// localhost:8969) and nothing leaves the machine. SENTRY_DSN in the environment overrides both.
enum Telemetry {
    static func start() {
        let env = ProcessInfo.processInfo.environment
        SentrySDK.start { o in
            // The SDK stays off without a DSN; this placeholder points at the local receiver.
            let hosted = env["SENTRY_DSN"] ?? (Bundle.main.infoDictionary?["SentryDSN"] as? String)
            o.dsn = hosted ?? "http://local@localhost:8969/0"
            // Local copies of events for `sentry local serve` (harmless when it isn't running).
            o.enableSpotlight = hosted == nil || env["SENTRY_SPOTLIGHT"] != nil
            o.spotlightUrl = env["SENTRY_SPOTLIGHT"] ?? "http://localhost:8969/stream"
            o.releaseName = "snatch-cam@" + ((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev")
            o.environment = hosted == nil ? "local" : "production"
            o.debug = env["SENTRY_DEBUG"] != nil
            o.sendDefaultPii = false
            o.tracesSampleRate = 0
            o.enableAppHangTracking = true
            // Off: breadcrumbs record the URL (query included) of every provider request, and failed-request
            // capture reports 5xx responses from them, a self-hosted custom endpoint included.
            o.enableNetworkBreadcrumbs = false
            o.enableCaptureFailedRequests = false
            o.enableNetworkTracking = false
        }
    }

    /// An error the user saw in the message bar.
    static func capture(_ error: Error, _ context: String) {
        // Swift errors otherwise arrive as only "SnatchError 2": send the readable text as the message.
        if error is CancellationError { return }
        let ns = error as NSError
        let event = Event(level: .error)
        event.message = SentryMessage(formatted: "\(error)")
        event.tags = ["where": context, "error.type": String(describing: type(of: error)),
                      "error.code": "\(ns.domain) \(ns.code)"]
        event.exceptions = [Exception(value: "\(error)", type: String(describing: type(of: error)))]
        SentrySDK.capture(event: event)
    }

    static func capture(message: String, problems: [String] = [], _ context: String) {
        SentrySDK.capture(message: message) { scope in
            scope.setTag(value: context, key: "where")
            if !problems.isEmpty { scope.setExtra(value: problems, key: "problems") }
        }
    }
}
