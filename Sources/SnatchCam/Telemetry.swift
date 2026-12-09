import Foundation
import Sentry

/// Crash and error reporting. By default everything goes to Sentry Local (`sentry local serve`, localhost:8969),
/// nothing leaves the machine. Set SENTRY_DSN to also send to a real Sentry project.
enum Telemetry {
    static func start() {
        let env = ProcessInfo.processInfo.environment
        SentrySDK.start { o in
            // The SDK stays off without a DSN; this placeholder points at the local receiver.
            o.dsn = env["SENTRY_DSN"] ?? "http://local@localhost:8969/0"
            o.enableSpotlight = true
            o.spotlightUrl = env["SENTRY_SPOTLIGHT"] ?? "http://localhost:8969/stream"
            o.releaseName = "snatch-cam@" + ((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev")
            o.environment = env["SENTRY_DSN"] == nil ? "local" : "production"
            o.debug = env["SENTRY_DEBUG"] != nil
            o.sendDefaultPii = false
            o.tracesSampleRate = 0
            o.enableAppHangTracking = true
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
