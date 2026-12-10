import Foundation
import Security

// MARK: - Registry

/// A hosted (or on-device) service that transcribes takes and/or writes their summaries.
public struct ProviderInfo: Sendable, Identifiable, Hashable {
    public enum Capability: String, Sendable { case transcription, summary }
    public var id: String
    public var name: String
    public var capabilities: Set<Capability>
    /// Default models, overridable per provider in Settings (`<id>.model` / `<id>.summary_model`).
    public var transcriptionModel: String?
    public var summaryModel: String?
    /// Environment variable that overrides the stored key.
    public var envKey: String?
    public var keyURL: String?
    /// The custom provider needs a base URL; Apple needs nothing.
    public var needsKey = true
    public var needsBaseURL = false
    /// False when the provider returns no word timings (click-to-seek and subtitles then use segment timings).
    public var wordTimestamps = true
    public var note: String?
}

public enum Providers {
    public static let apple = ProviderInfo(
        id: "apple", name: "Apple (on-device)", capabilities: [.transcription, .summary], needsKey: false,
        note: "Private and free. Summaries need Apple Intelligence.")
    public static let xai = ProviderInfo(
        id: "xai", name: "xAI (Grok)", capabilities: [.transcription, .summary], summaryModel: "grok-4",
        envKey: "XAI_API_KEY", keyURL: "https://console.x.ai")
    public static let openai = ProviderInfo(
        id: "openai", name: "OpenAI", capabilities: [.transcription, .summary], transcriptionModel: "whisper-1", summaryModel: "gpt-5-mini",
        envKey: "OPENAI_API_KEY", keyURL: "https://platform.openai.com/api-keys",
        note: "whisper-1 gives word timings; gpt-4o-transcribe models give text and segments only.")
    public static let groq = ProviderInfo(
        id: "groq", name: "Groq", capabilities: [.transcription, .summary], transcriptionModel: "whisper-large-v3-turbo",
        summaryModel: "llama-3.3-70b-versatile", envKey: "GROQ_API_KEY", keyURL: "https://console.groq.com/keys")
    public static let deepgram = ProviderInfo(
        id: "deepgram", name: "Deepgram", capabilities: [.transcription], transcriptionModel: "nova-3",
        envKey: "DEEPGRAM_API_KEY", keyURL: "https://console.deepgram.com")
    public static let assemblyai = ProviderInfo(
        id: "assemblyai", name: "AssemblyAI", capabilities: [.transcription], transcriptionModel: "universal",
        envKey: "ASSEMBLYAI_API_KEY", keyURL: "https://www.assemblyai.com/app/api-keys")
    public static let elevenlabs = ProviderInfo(
        id: "elevenlabs", name: "ElevenLabs Scribe", capabilities: [.transcription], transcriptionModel: "scribe_v1",
        envKey: "ELEVENLABS_API_KEY", keyURL: "https://elevenlabs.io/app/settings/api-keys")
    public static let google = ProviderInfo(
        id: "google", name: "Google Cloud Speech", capabilities: [.transcription], transcriptionModel: "latest_long",
        envKey: "GOOGLE_API_KEY", keyURL: "https://console.cloud.google.com/apis/credentials",
        note: "An API key with the Cloud Speech-to-Text API enabled on its project.")
    public static let anthropic = ProviderInfo(
        id: "anthropic", name: "Anthropic (Claude)", capabilities: [.summary], summaryModel: "claude-opus-5-5",
        envKey: "ANTHROPIC_API_KEY", keyURL: "https://platform.claude.com/settings/keys")
    public static let custom = ProviderInfo(
        id: "custom", name: "Custom (OpenAI-compatible)", capabilities: [.transcription, .summary],
        transcriptionModel: "whisper-1", summaryModel: nil, envKey: "SNATCH_CUSTOM_API_KEY", needsBaseURL: true,
        note: "Any server with /audio/transcriptions and /chat/completions: a local or self-hosted Whisper, a proxy, another vendor.")

    public static let all = [apple, xai, openai, groq, deepgram, assemblyai, elevenlabs, google, anthropic, custom]
    public static func info(_ id: String) -> ProviderInfo? { all.first { $0.id == id } }
    public static var transcription: [ProviderInfo] { all.filter { $0.capabilities.contains(.transcription) } }
    public static var summary: [ProviderInfo] { all.filter { $0.capabilities.contains(.summary) } }
}

// MARK: - Credentials

/// Where secrets are kept: the login Keychain, or a stand-in in tests.
protocol SecretStore: Sendable {
    /// When the item last changed, or nil when there is none. Reads attributes only, so macOS never asks.
    func modified(_ service: String) -> Date?
    func read(_ service: String) -> SecretRead
    /// Adds the item, or updates it in place. When it throws, whatever was stored before is still there.
    func save(_ secret: String, service: String) throws
    /// Removing an item that isn't there is not an error.
    func delete(_ service: String) throws
    /// Saves a secret the caller already holds again, so the item gets this build's access list.
    func reshare(_ secret: String, service: String) throws
}

extension SecretStore {
    func reshare(_ secret: String, service: String) throws { try save(secret, service: service) }
}

enum SecretRead: Equatable { case found(String), missing, denied(Int32) }

/// API keys: the provider's environment variable, else the login Keychain (one item per provider).
///
/// macOS asks "allow access to this item?" whenever a program not on the item's access list reads its secret.
/// So: checking whether a key exists reads only attributes (never prompts); a secret is read once and kept in
/// memory until its item changes; and keys are saved with both the app and the `snatch` CLI on the access list.
public enum Credentials {
    static let legacyService = "Recorder xAI API key"

    /// The keys of this process. Tests bind their own (`Credentials.$vault.withValue`), with a store in memory.
    @TaskLocal static var vault = Vault(store: KeychainStore(), env: ProcessInfo.processInfo.environment)

    final class Vault: @unchecked Sendable {
        let store: any SecretStore
        let env: [String: String]
        /// How long a refused Keychain prompt stands before the next read asks again.
        let deniedFor: TimeInterval
        // The secret and its item's modification date: a key saved, replaced or removed by the other program (the
        // CLI while the app runs) changes the date, and the next use reads it again. "No key" is never cached.
        private var cache: [String: (key: String, modified: Date)] = [:]
        private var denied: [String: Date] = [:]
        private let lock = NSLock()

        init(store: any SecretStore, env: [String: String], deniedFor: TimeInterval = 60) {
            self.store = store; self.env = env; self.deniedFor = deniedFor
        }

        /// SNATCH_HOME means a throwaway library (tests, experiments): those runs may use the saved keys but must
        /// not replace or remove them.
        var readOnly: Bool { !(env["SNATCH_HOME"] ?? "").isEmpty }

        func fromEnvironment(_ provider: String) -> String? {
            Providers.info(provider)?.envKey.flatMap { env[$0] }.flatMap { $0.isEmpty ? nil : $0 }
        }

        var loadedSecrets: [String] {
            Providers.all.compactMap { fromEnvironment($0.id) } + lock.withLock { cache.values.map(\.key) }
        }

        func key(_ provider: String) -> String? {
            if let k = fromEnvironment(provider) { return k }
            let service = Credentials.service(provider)
            guard let stamp = store.modified(service) else {
                lock.withLock { cache[provider] = nil }
                // Saved before the rename ("Recorder"): move it to the new item. The old item goes only once the
                // new one exists.
                if provider == "xai", store.modified(legacyService) != nil, case .found(let old) = store.read(legacyService) {
                    if (try? setKey(old, for: "xai")) != nil { try? store.delete(legacyService) }
                    return old
                }
                return nil
            }
            let (cached, refused) = lock.withLock { (cache[provider], denied[provider]) }
            if let cached, cached.modified == stamp { return cached.key }
            // "Deny" stands for a minute, so one take doesn't ask three times, but not for the rest of the session.
            if let refused, Date() < refused { return nil }
            switch store.read(service) {
            case .found(let k):
                lock.withLock { cache[provider] = (k, stamp); denied[provider] = nil }
                return k
            case .missing: return nil
            case .denied:
                lock.withLock { cache[provider] = nil; denied[provider] = Date().addingTimeInterval(deniedFor) }
                return nil
            }
        }

        func hasKey(_ provider: String) -> Bool {
            fromEnvironment(provider) != nil || store.modified(Credentials.service(provider)) != nil
                || (provider == "xai" && store.modified(legacyService) != nil)
        }

        func setKey(_ key: String?, for provider: String) throws {
            guard !readOnly else {
                throw SnatchError.permission("SNATCH_HOME is set (a throwaway library), so saved keys are not changed\(Providers.info(provider)?.envKey.map { "; set \($0) for this run" } ?? "")")
            }
            let service = Credentials.service(provider)
            guard let key, !key.isEmpty else {
                try store.delete(service)
                lock.withLock { cache[provider] = nil; denied[provider] = nil }
                return
            }
            // Throws before anything is forgotten: a failed save leaves the old key in the Keychain and in memory.
            try store.save(key, service: service)
            let stamp = store.modified(service)
            lock.withLock { cache[provider] = stamp.map { (key, $0) }; denied[provider] = nil }
        }
    }

    static func service(_ provider: String) -> String {
        provider == "xai" ? "Snatch Cam xAI API key" : "Snatch Cam API key: \(provider)"
    }

    /// The key. The Keychain secret is read the first time, and again only after its item has changed.
    public static func key(_ provider: String) -> String? { vault.key(provider) }

    /// Every key this process holds (environment and those already read from the Keychain; never reads one):
    /// what `Redact` removes from error text.
    public static var loadedSecrets: [String] { vault.loadedSecrets }

    /// Whether a key is set, without reading the secret (no Keychain prompt).
    public static func hasKey(_ provider: String) -> Bool { vault.hasKey(provider) }

    public static func keyFromEnvironment(_ provider: String) -> Bool { vault.fromEnvironment(provider) != nil }

    /// Saves, replaces or (nil) removes a key. When it throws, the key that was there is still there.
    public static func setKey(_ key: String?, for provider: String) throws { try vault.setKey(key, for: provider) }

    /// Re-saves a key read from an item made before keys were shared, so the app and the CLI stop asking.
    /// Runs once per provider (it may itself ask once).
    public static func shareExistingKeys() {
        let done = UserDefaults.standard
        for p in Providers.all where p.needsKey && !keyFromEnvironment(p.id) && vault.store.modified(service(p.id)) != nil {
            let flag = "keychainShared.\(p.id)"
            guard !done.bool(forKey: flag), let k = key(p.id) else { continue }
            if !vault.readOnly, (try? vault.store.reshare(k, service: service(p.id))) != nil { done.set(true, forKey: flag) }
        }
    }

    // Kept for the CLI's `config xai-key` and older callers.
    public static var xaiKey: String? { key("xai") }
    public static func setXAIKey(_ key: String?) throws { try setKey(key, for: "xai") }
}

/// The login Keychain: one generic-password item per service.
struct KeychainStore: SecretStore {
    private func base(_ service: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] }

    private func failure(_ what: String, _ st: OSStatus) -> SnatchError {
        .permission("Keychain: could not \(what) the key (\(SecCopyErrorMessageString(st, nil) as String? ?? "error") [\(st)])")
    }

    func modified(_ service: String) -> Date? {
        var q = base(service)
        q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return (out as? [String: Any])?[kSecAttrModificationDate as String] as? Date ?? .distantPast
    }

    func read(_ service: String) -> SecretRead {
        var q = base(service)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return .missing }
        guard st == errSecSuccess, let d = out as? Data, let s = String(data: d, encoding: .utf8) else { return .denied(st) }
        return .found(s)
    }

    private func add(_ secret: String, service: String, shared: Bool = true) -> OSStatus {
        var add = base(service)
        add[kSecValueData as String] = Data(secret.utf8)
        add[kSecAttrLabel as String] = service
        if shared, let access = sharedAccess(service) { add[kSecAttrAccess as String] = access }
        return SecItemAdd(add as CFDictionary, nil)
    }

    func save(_ secret: String, service: String) throws {
        var st = add(secret, service: service)
        // There already: change the secret in place. (Deleting first loses the old key when the add then fails.)
        if st == errSecDuplicateItem { st = SecItemUpdate(base(service) as CFDictionary, [kSecValueData as String: Data(secret.utf8)] as CFDictionary) }
        guard st == errSecSuccess else { throw failure("save", st) }
    }

    /// An item's access list is only set when it is made, so this one has to remove it first. The secret is the
    /// one already stored: if the new item can't be made with the shared list, it is put back without one.
    func reshare(_ secret: String, service: String) throws {
        try delete(service)
        let st = add(secret, service: service)
        guard st != errSecSuccess else { return }
        // Still a failure (it is tried again at the next launch), but not a lost key.
        _ = add(secret, service: service, shared: false)
        throw failure("share", st)
    }

    func delete(_ service: String) throws {
        let st = SecItemDelete(base(service) as CFDictionary)
        guard st == errSecSuccess || st == errSecItemNotFound else { throw failure("remove", st) }
    }

    /// An access list naming this program and its sibling (the app and the CLI live in the same bundle folder),
    /// so either can read the key without asking.
    private func sharedAccess(_ service: String) -> SecAccess? {
        guard let me = Bundle.main.executableURL ?? URL(string: "file://" + CommandLine.arguments[0]) else { return nil }
        let dir = me.deletingLastPathComponent()
        var apps: [SecTrustedApplication] = []
        for path in Set([me.path, dir.appendingPathComponent("snatch").path, dir.appendingPathComponent("SnatchCam").path]) {
            var app: SecTrustedApplication?
            if FileManager.default.fileExists(atPath: path), SecTrustedApplicationCreateFromPath(path, &app) == errSecSuccess, let app {
                apps.append(app)
            }
        }
        var access: SecAccess?
        guard SecAccessCreate(service as CFString, apps as CFArray, &access) == errSecSuccess else { return nil }
        return access
    }
}

// MARK: - Settings

/// Which providers to use, models and the custom endpoint. Stored in the library database so the app, the CLI
/// and the MCP server agree. Keys are never stored here.
public struct TranscriptionSettings: Codable, Sendable, Equatable {
    /// nil = automatic: the first provider with a key (xAI, OpenAI, Deepgram, AssemblyAI, ElevenLabs, Groq, Google,
    /// custom), else Apple on-device.
    public var transcription: String?
    public var summary: String?
    /// Per provider: transcription model and summary model overrides.
    public var models: [String: String] = [:]
    public var summaryModels: [String: String] = [:]
    public var customBaseURL: String?
    /// The language spoken in takes: a code ("en", "fr"), "auto" to let the provider detect it, or nil for this Mac's language.
    public var language: String?

    public init() {}

    /// What providers are given: a language code, or nil to detect. (Apple and Google cannot detect and then use
    /// this Mac's language.)
    public var languageCode: String? {
        switch language?.trimmingCharacters(in: .whitespaces).lowercased() {
        case nil, ""?: Locale.current.language.languageCode?.identifier ?? "en"
        case "auto"?: nil
        case let code?: code
        }
    }

    static let autoOrder = ["xai", "openai", "deepgram", "assemblyai", "elevenlabs", "groq", "google", "custom"]

    func usable(_ id: String) -> Bool {
        guard let p = Providers.info(id) else { return false }
        // A base URL that is missing or malformed (saved by an older build) is not a provider to pick automatically.
        if p.needsBaseURL { return customBaseURL.flatMap({ try? Self.validBaseURL($0) }) != nil }
        return !p.needsKey || Credentials.hasKey(id)
    }

    /// A custom base URL in the form it is used: trimmed, without a trailing slash, http(s) with a host.
    /// Throws for anything a request could not be built from ("http://exa mple.com/v1", "http://[::1/v1", "localhost:8000").
    public static func validBaseURL(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        func bad(_ why: String) -> SnatchError { .capture("custom base URL: \(why) (expected something like https://example.com/v1)") }
        guard !s.isEmpty else { throw bad("empty") }
        guard !s.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else { throw bad("contains a space") }
        guard let c = URLComponents(string: s), URL(string: s) != nil else { throw bad("not a URL") }
        guard let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https" else { throw bad("must start with http:// or https://") }
        guard let host = c.host, !host.isEmpty else { throw bad("no host") }
        // Requests append "/models", "/chat/completions"…: a query or fragment would swallow the path.
        guard c.query == nil, c.fragment == nil else { throw bad("must not have a ?query or #fragment") }
        // A password here would end up in the settings database and in error text: the key field is for that.
        guard c.user == nil, c.password == nil else { throw bad("put the key in the API key field, not in the URL") }
        return s
    }

    /// The provider that will transcribe the next take.
    public var effectiveTranscription: String {
        if let t = transcription, Providers.info(t) != nil { return t }
        return Self.autoOrder.first { Providers.info($0)!.capabilities.contains(.transcription) && Credentials.hasKey($0) && usable($0) } ?? "apple"
    }

    public var effectiveSummary: String {
        if let s = summary, Providers.info(s) != nil { return s }
        let order = ["xai", "anthropic", "openai", "groq", "custom"]
        return order.first { Credentials.hasKey($0) && usable($0) } ?? "apple"
    }

    public func transcriptionModel(_ id: String) -> String? {
        models[id].flatMap { $0.isEmpty ? nil : $0 } ?? Providers.info(id)?.transcriptionModel
    }

    public func summaryModel(_ id: String) -> String? {
        if id == "xai", let env = ProcessInfo.processInfo.environment["SNATCH_XAI_MODEL"], !env.isEmpty { return env }
        return summaryModels[id].flatMap { $0.isEmpty ? nil : $0 } ?? Providers.info(id)?.summaryModel
    }
}

extension Library {
    public func setting(_ key: String) throws -> String? {
        try db.query("SELECT value FROM settings WHERE key = ?", [key]).first?["value"]?.text
    }

    public func setSetting(_ key: String, _ value: String?) throws {
        if let value {
            try db.run("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value])
        } else {
            try db.run("DELETE FROM settings WHERE key = ?", [key])
        }
    }

    /// Where new projects go (a folder per project inside it): Settings › Recording, default ~/Movies/Snatch Cam.
    public var projectsFolder: URL {
        get { ((try? setting("projects_folder")) ?? nil).map { URL(fileURLWithPath: $0) } ?? root }
    }

    public func setProjectsFolder(_ url: URL?) throws { try setSetting("projects_folder", url?.path) }

    public var transcriptionSettings: TranscriptionSettings {
        get {
            guard let s = try? setting("transcription"), let d = s.data(using: .utf8),
                  let v = try? JSONDecoder().decode(TranscriptionSettings.self, from: d) else { return TranscriptionSettings() }
            return v
        }
    }

    /// Throws (and saves nothing) when the custom base URL is malformed: the app, the CLI and MCP all save through here.
    public func saveTranscriptionSettings(_ s: TranscriptionSettings) throws {
        var s = s
        if let u = s.customBaseURL { s.customBaseURL = try TranscriptionSettings.validBaseURL(u) }
        let d = try JSONEncoder().encode(s)
        try setSetting("transcription", String(decoding: d, as: UTF8.self))
    }
}

// MARK: - Factory

extension ProviderInfo {
    func baseURL(_ settings: TranscriptionSettings) -> String? {
        switch id {
        case "xai": "https://api.x.ai/v1"
        case "openai": "https://api.openai.com/v1"
        case "groq": "https://api.groq.com/openai/v1"
        case "custom": settings.customBaseURL.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        default: nil
        }
    }

    /// `base` + `path` as a URL. Throws instead of trapping: the custom base URL is typed by a person (or an agent).
    static func endpoint(_ base: String, _ path: String) throws -> URL {
        guard let url = URL(string: try TranscriptionSettings.validBaseURL(base) + path) else {
            throw SnatchError.capture("custom base URL: not a URL (expected something like https://example.com/v1)")
        }
        return url
    }
}

enum ProviderFactory {
    static func transcriber(_ id: String, settings: TranscriptionSettings) throws -> any TranscriptionProvider {
        guard let p = Providers.info(id), p.capabilities.contains(.transcription) else {
            throw SnatchError.capture("unknown transcription provider \(id) (\(Providers.transcription.map(\.id).joined(separator: ", ")))")
        }
        if id == "apple" { return AppleTranscriber() }
        let key = Credentials.key(id)
        if p.needsKey && !p.needsBaseURL && key == nil {
            throw SnatchError.permission("no \(p.name) API key: add one in Snatch Cam › Settings (⌘,), run `snatch config key \(id) --stdin`\(p.envKey.map { ", or set \($0)" } ?? "")")
        }
        let model = settings.transcriptionModel(id)
        switch id {
        case "xai": return XAITranscriber(key: key!)
        case "openai", "groq", "custom":
            guard let base = p.baseURL(settings) else { throw SnatchError.capture("custom provider: set its base URL in Settings") }
            // OpenAI and Groq accept 25 MB per request: ~10 minutes of 16 kHz FLAC is well under that.
            return OpenAICompatibleTranscriber(name: id, baseURL: base, key: key, model: model ?? "whisper-1", chunkSeconds: 600)
        case "deepgram": return DeepgramTranscriber(key: key!, model: model ?? "nova-3")
        case "assemblyai": return AssemblyAITranscriber(key: key!, model: model ?? "universal")
        case "elevenlabs": return ElevenLabsTranscriber(key: key!, model: model ?? "scribe_v1")
        case "google": return GoogleSpeechTranscriber(key: key!, model: model ?? "latest_long")
        default: throw SnatchError.capture("unknown transcription provider \(id)")
        }
    }

    static func summarizer(_ id: String, settings: TranscriptionSettings) -> (any Summarizer)? {
        guard let p = Providers.info(id), p.capabilities.contains(.summary) else { return nil }
        if id == "apple" { return AppleSummarizer.isAvailable ? AppleSummarizer() : nil }
        let key = Credentials.key(id)
        guard key != nil || p.needsBaseURL, let model = settings.summaryModel(id) ?? (p.needsBaseURL ? nil : p.summaryModel) else { return nil }
        if id == "anthropic" { return AnthropicSummarizer(key: key!, model: model) }
        guard let base = p.baseURL(settings) else { return nil }
        return OpenAICompatibleSummarizer(name: id, baseURL: base, key: key, model: model)
    }
}

// MARK: - Key check

public enum ProviderCheck {
    /// The request `test` sends, or nil when the provider needs no key. Keys travel in headers only: a URL ends up
    /// in error text, logs and breadcrumbs.
    static func request(_ id: String, key: String?, baseURL: String? = nil) throws -> URLRequest? {
        var settings = TranscriptionSettings(); settings.customBaseURL = baseURL
        guard let p = Providers.info(id) else { throw SnatchError.notFound(id) }
        var req: URLRequest
        switch id {
        case "xai", "openai", "groq", "custom":
            guard let base = p.baseURL(settings) else { throw SnatchError.capture("set the base URL first") }
            req = URLRequest(url: try ProviderInfo.endpoint(base, "/models"))
            if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        case "deepgram":
            req = URLRequest(url: URL(string: "https://api.deepgram.com/v1/projects")!)
            req.setValue("Token \(key ?? "")", forHTTPHeaderField: "Authorization")
        case "assemblyai":
            req = URLRequest(url: URL(string: "https://api.assemblyai.com/v2/transcript?limit=1")!)
            req.setValue(key ?? "", forHTTPHeaderField: "Authorization")
        case "elevenlabs":
            req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/models")!)
            req.setValue(key ?? "", forHTTPHeaderField: "xi-api-key")
        case "google":
            req = GoogleSpeechTranscriber.request("operations?pageSize=1", key: key ?? "")
        case "anthropic":
            req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!)
            req.setValue(key ?? "", forHTTPHeaderField: "x-api-key")
            req.setValue(AnthropicSummarizer.apiVersion, forHTTPHeaderField: "anthropic-version")
        default:
            return nil
        }
        req.timeoutInterval = 15
        return req
    }

    /// A cheap authenticated request (listing models or projects): proves the key and endpoint work, costs nothing.
    /// A failure's text never contains the key.
    public static func test(_ id: String, key: String?, baseURL: String? = nil) async -> Result<String, Error> {
        let secrets = Credentials.loadedSecrets + [key].compactMap { $0 }
        do {
            guard let req = try request(id, key: key, baseURL: baseURL) else { return .success("No key needed") }
            let (data, resp) = try await HTTP.transport(req, .none)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) { return .success("Key works") }
            return .failure(SnatchError.permission(Redact.text("HTTP \(code): \(String(decoding: data.prefix(200), as: UTF8.self))", secrets: secrets)))
        } catch { return .failure(Redact.sanitized(error, secrets: secrets)) }
    }
}

// MARK: - HTTP helpers

enum HTTP {
    /// A multipart form whose file parts stay on disk: the body is written to a temporary file and uploaded from
    /// there, so an hour of audio is never held in memory (twice, with the form around it).
    struct Multipart {
        private enum Part { case text(String), file(URL) }
        let boundary = "snatch-\(UUID().uuidString)"
        private var parts: [Part] = []
        mutating func field(_ name: String, _ value: String) {
            parts.append(.text("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"))
        }
        mutating func file(_ name: String, filename: String, type: String, url: URL) {
            parts.append(.text("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n"))
            parts.append(.file(url))
            parts.append(.text("\r\n"))
        }
        var contentType: String { "multipart/form-data; boundary=\(boundary)" }

        func write(to dst: URL) throws {
            FileManager.default.createFile(atPath: dst.path, contents: nil)
            let out = try FileHandle(forWritingTo: dst)
            defer { try? out.close() }
            for p in parts + [.text("--\(boundary)--\r\n")] {
                switch p {
                case .text(let s): try out.write(contentsOf: Data(s.utf8))
                case .file(let url):
                    let input = try FileHandle(forReadingFrom: url)
                    defer { try? input.close() }
                    while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
                }
            }
        }

        /// POSTs the form with `req` (its Content-Type is set here) and returns the response body.
        func send(_ req: URLRequest, _ who: String) async throws -> Data {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("snatch-form-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try write(to: tmp)
            var req = req
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            return try await HTTP.send(req, body: .file(tmp), who)
        }
    }

    enum Body: Sendable { case none, data(Data), file(URL) }
    typealias Transport = @Sendable (URLRequest, Body) async throws -> (Data, URLResponse)

    /// How requests reach the network: URLSession, or a stand-in bound by a test (`HTTP.$transport.withValue`).
    @TaskLocal static var transport: Transport = { req, body in
        switch body {
        case .none: try await URLSession.shared.data(for: req)
        case .data(let d): try await URLSession.shared.upload(for: req, from: d)
        case .file(let url): try await URLSession.shared.upload(for: req, fromFile: url)
        }
    }

    /// Seconds to wait before retry 1, 2, 3 of a request that hit a rate limit, a server error or a dropped connection.
    static let backoff: [Double] = [2, 6, 18]

    /// Whether sending the same request again can help, and the server's Retry-After (seconds), if it gave one.
    static func retryable(_ code: Int, _ resp: URLResponse) -> (Bool, Double?) {
        let after = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap { Double($0) }
        return ([408, 429, 500, 502, 503, 504, 529].contains(code), after)
    }

    /// Not a timeout: these requests wait up to 15 minutes for one, and three more of those help nobody.
    static func retryable(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        return [.networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(e.code)
    }

    /// The secrets a request carries in its headers: scrubbed from any error it produces, even if the Keychain
    /// cache no longer holds them.
    static func secrets(in req: URLRequest) -> [String] {
        (req.allHTTPHeaderFields ?? [:]).filter { ["authorization", "x-api-key", "xi-api-key", "x-goog-api-key"].contains($0.key.lowercased()) }
            .flatMap { [$0.value] + $0.value.split(separator: " ").dropFirst().map(String.init) } + Credentials.loadedSecrets
    }

    /// Sends a request and returns the body, throwing with the provider's name and error text on a non-2xx status.
    /// A 429, a 5xx or a dropped connection is tried again (three times, with a growing pause): one busy moment
    /// at the provider should not fail a take, or throw away the chunks already transcribed.
    /// Whatever is thrown is safe to store and show: no key, no URL query, no NSError dump.
    static func send(_ req: URLRequest, body: Body = .none, _ who: String) async throws -> Data {
        let secrets = secrets(in: req)
        var attempt = 0
        while true {
            let data: Data, resp: URLResponse
            do { (data, resp) = try await transport(req, body) } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if retryable(error), attempt < backoff.count {
                    try await Poll.sleep(backoff[attempt]); attempt += 1
                    continue
                }
                throw SnatchError.writer("\(who): \(Redact.describe(error, secrets: secrets))")
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) { return data }
            let (again, after) = retryable(code, resp)
            if again, attempt < backoff.count {
                try await Poll.sleep(min(60, max(backoff[attempt], after ?? 0))); attempt += 1
                continue
            }
            // Some servers quote the request (or the key they rejected) back in the error body.
            throw SnatchError.writer("\(who) HTTP \(code): \(Redact.text(String(decoding: data.prefix(500), as: UTF8.self), secrets: secrets))")
        }
    }

    static func json(_ data: Data) throws -> [String: Any] {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw SnatchError.writer("unexpected response") }
        return o
    }
}

/// Waiting for a provider's job (AssemblyAI, Google) with an end: a job that never leaves "processing", or a
/// response whose status field is missing or renamed, fails the take instead of holding the queue forever.
enum Poll {
    enum Step<T> { case done(T), pending, unknown(String) }

    /// Tests bind a stand-in so no time passes.
    @TaskLocal static var sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    /// Calls `step` every `interval` seconds until it is done. Throws after `deadline` seconds of waiting, or when
    /// the status is one this code does not know `maxUnknown` times in a row.
    static func until<T>(_ who: String, every interval: Double, deadline: Double, maxUnknown: Int = 5,
                         _ step: () async throws -> Step<T>) async throws -> T {
        let started = Date()
        var slept = 0.0, unknown = 0
        while true {
            try await sleep(interval)
            slept += interval
            switch try await step() {
            case .done(let v): return v
            case .pending: unknown = 0
            case .unknown(let what):
                unknown += 1
                if unknown >= maxUnknown { throw SnatchError.writer("\(who): unexpected status \(what) \(unknown) times in a row; gave up") }
            }
            if max(slept, Date().timeIntervalSince(started)) >= deadline {
                throw SnatchError.writer("\(who): still not finished after \(Int(deadline / 60)) min; gave up")
            }
        }
    }
}

/// Splits audio into FLAC chunks for providers with upload limits, then joins the transcripts with time offsets.
enum Chunked {
    static func transcribe(_ audio: URL, chunkSeconds: Double, name: String,
                           _ one: (URL) async throws -> (text: String, words: [Transcript.Word], language: String?)) async throws -> Transcript {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snatch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let chunks = try AudioPrep.speechFLACChunks(from: audio, seconds: chunkSeconds, in: dir)
        var texts: [String] = [], words: [Transcript.Word] = [], language: String?
        for c in chunks {
            let r = try await one(c.url)
            let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            texts.append(text)
            // Text without timings (the gpt-4o transcribe models): spread it over the chunk, so the take still has
            // segments and subtitles instead of "No dialogue".
            words += r.words.isEmpty ? Transcript.words(fromSegments: [(text, c.offset, c.offset + c.duration)])
                : r.words.map { var w = $0; w.start += c.offset; w.end += c.offset; return w }
            language = language ?? r.language
        }
        let duration = chunks.last.map { $0.offset + $0.duration }
        return Transcript(provider: name, language: language, durationSeconds: duration, source: audio.lastPathComponent,
                          text: texts.filter { !$0.isEmpty }.joined(separator: " "), words: words)
    }
}

extension Transcript {
    /// When a provider gives only segments, spread each segment's words evenly over its time span: coarse, but
    /// click-to-seek and subtitles still land within a second or so.
    static func words(fromSegments segments: [(text: String, start: Double, end: Double)]) -> [Word] {
        segments.flatMap { seg -> [Word] in
            let parts = seg.text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !parts.isEmpty else { return [] }
            let step = max(seg.end - seg.start, 0.01) / Double(parts.count)
            return parts.enumerated().map { i, p in Word(text: p, start: seg.start + Double(i) * step, end: seg.start + Double(i + 1) * step) }
        }
    }
}

// MARK: - OpenAI-compatible (OpenAI, Groq, custom)

public struct OpenAICompatibleTranscriber: TranscriptionProvider {
    public let name: String
    let baseURL: String
    let key: String?
    let model: String
    let chunkSeconds: Double

    public func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        // verbose_json (with word timings) is what Whisper models return; the gpt-4o transcribe models only do json.
        let verbose = !model.hasPrefix("gpt-")
        return try await Chunked.transcribe(audio, chunkSeconds: chunkSeconds, name: name) { chunk in
            var form = HTTP.Multipart()
            form.field("model", model)
            if let language { form.field("language", language) }
            form.field("response_format", verbose ? "verbose_json" : "json")
            if verbose {
                form.field("timestamp_granularities[]", "word")
                form.field("timestamp_granularities[]", "segment")
            }
            form.file("file", filename: "audio.flac", type: "audio/flac", url: chunk)
            var req = URLRequest(url: try ProviderInfo.endpoint(baseURL, "/audio/transcriptions"))
            req.httpMethod = "POST"; req.timeoutInterval = 600
            if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            let o = try HTTP.json(try await form.send(req, name))
            let text = o["text"] as? String ?? ""
            var words = (o["words"] as? [[String: Any]] ?? []).compactMap { w -> Transcript.Word? in
                guard let t = w["word"] as? String, let s = w["start"] as? Double, let e = w["end"] as? Double else { return nil }
                return .init(text: t.trimmingCharacters(in: .whitespaces), start: s, end: e)
            }
            if words.isEmpty, let segs = o["segments"] as? [[String: Any]] {
                words = Transcript.words(fromSegments: segs.compactMap { s in
                    guard let t = s["text"] as? String, let a = s["start"] as? Double, let b = s["end"] as? Double else { return nil }
                    return (t, a, b)
                })
            }
            return (text, words, o["language"] as? String)
        }
    }
}

public struct OpenAICompatibleSummarizer: Summarizer {
    public let name: String
    let baseURL: String
    let key: String?
    let model: String

    public func complete(system: String, user: String) async throws -> String {
        var req = URLRequest(url: try ProviderInfo.endpoint(baseURL, "/chat/completions"))
        req.httpMethod = "POST"; req.timeoutInterval = 180
        if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "messages": [
            ["role": "system", "content": system],
            ["role": "user", "content": user],
        ]])
        let o = try HTTP.json(try await HTTP.send(req, "\(name) chat"))
        guard let msg = ((o["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String else {
            throw SnatchError.writer("\(name) chat: no message in response")
        }
        return msg
    }
}

// MARK: - Anthropic (summaries)

/// Claude Messages API over raw HTTP (there is no official Swift SDK).
public struct AnthropicSummarizer: Summarizer {
    public let name = "anthropic"
    static let apiVersion = "2026-10-21"
    let key: String
    let model: String

    public func complete(system: String, user: String) async throws -> String {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"; req.timeoutInterval = 300
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // If a safety classifier declines, the API re-runs the request on a fallback model inside the same call.
        req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "max_tokens": 16000,
            "system": system,
            "messages": [["role": "user", "content": user]],
            "fallbacks": "default",
        ])
        let o = try HTTP.json(try await HTTP.send(req, "Anthropic"))
        if (o["stop_reason"] as? String) == "refusal" { throw SnatchError.writer("Anthropic declined this request") }
        let text = (o["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw SnatchError.writer("Anthropic: empty response") }
        return text
    }
}

// MARK: - Deepgram

public struct DeepgramTranscriber: TranscriptionProvider {
    public let name = "deepgram"
    let key: String
    let model: String

    public func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        let flac = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        defer { try? FileManager.default.removeItem(at: flac) }
        try AudioPrep.speechFLAC(from: audio, to: flac)
        var c = URLComponents(string: "https://api.deepgram.com/v1/listen")!
        c.queryItems = [URLQueryItem(name: "model", value: model), URLQueryItem(name: "smart_format", value: "true"),
                        URLQueryItem(name: "punctuate", value: "true")]
        c.queryItems! += language.map { [URLQueryItem(name: "language", value: $0)] } ?? [URLQueryItem(name: "detect_language", value: "true")]
        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"; req.timeoutInterval = 900
        req.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("audio/flac", forHTTPHeaderField: "Content-Type")
        let o = try HTTP.json(try await HTTP.send(req, body: .file(flac), "Deepgram"))
        let results = o["results"] as? [String: Any]
        let channel = (results?["channels"] as? [[String: Any]])?.first
        let alt = (channel?["alternatives"] as? [[String: Any]])?.first
        let words = (alt?["words"] as? [[String: Any]] ?? []).compactMap { w -> Transcript.Word? in
            guard let t = (w["punctuated_word"] ?? w["word"]) as? String, let s = w["start"] as? Double, let e = w["end"] as? Double else { return nil }
            return .init(text: t, start: s, end: e, speaker: w["speaker"] as? Int)
        }
        let meta = o["metadata"] as? [String: Any]
        return Transcript(provider: name, language: channel?["detected_language"] as? String ?? language, durationSeconds: meta?["duration"] as? Double,
                          source: audio.lastPathComponent, text: alt?["transcript"] as? String ?? "", words: words)
    }
}

// MARK: - AssemblyAI

public struct AssemblyAITranscriber: TranscriptionProvider {
    public let name = "assemblyai"
    let key: String
    let model: String

    public func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        let flac = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        defer { try? FileManager.default.removeItem(at: flac) }
        try AudioPrep.speechFLAC(from: audio, to: flac)
        func request(_ path: String, method: String = "GET") -> URLRequest {
            var r = URLRequest(url: URL(string: "https://api.assemblyai.com/v2/" + path)!)
            r.httpMethod = method; r.timeoutInterval = 600
            r.setValue(key, forHTTPHeaderField: "Authorization")
            return r
        }
        var up = request("upload", method: "POST")
        up.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        guard let uploadURL = try HTTP.json(try await HTTP.send(up, body: .file(flac), "AssemblyAI upload"))["upload_url"] as? String else {
            throw SnatchError.writer("AssemblyAI: no upload_url")
        }
        var create = request("transcript", method: "POST")
        create.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["audio_url": uploadURL, "speech_model": model, "punctuate": true, "format_text": true]
        if let language { body["language_code"] = language } else { body["language_detection"] = true }
        create.httpBody = try JSONSerialization.data(withJSONObject: body)
        guard let id = try HTTP.json(try await HTTP.send(create, "AssemblyAI"))["id"] as? String else { throw SnatchError.writer("AssemblyAI: no id") }
        // Usually done in a fraction of the audio's length: a quarter of an hour plus twice the length is "stuck".
        return try await Poll.until("AssemblyAI", every: 3, deadline: 900 + 2 * (AudioPrep.seconds(of: flac) ?? 3600)) {
            let o = try HTTP.json(try await HTTP.send(request("transcript/\(id)"), "AssemblyAI"))
            switch o["status"] as? String {
            case "completed":
                let words = (o["words"] as? [[String: Any]] ?? []).compactMap { w -> Transcript.Word? in
                    guard let t = w["text"] as? String, let s = w["start"] as? Double, let e = w["end"] as? Double else { return nil }
                    return .init(text: t, start: s / 1000, end: e / 1000)
                }
                return .done(Transcript(provider: name, language: o["language_code"] as? String, durationSeconds: o["audio_duration"] as? Double,
                                        source: audio.lastPathComponent, text: o["text"] as? String ?? "", words: words))
            case "error": throw SnatchError.writer("AssemblyAI: \(o["error"] as? String ?? "failed")")
            case "queued", "processing": return .pending
            case let other: return .unknown(other.map { "\"\($0.prefix(40))\"" } ?? "(none)")
            }
        }
    }
}

// MARK: - ElevenLabs

public struct ElevenLabsTranscriber: TranscriptionProvider {
    public let name = "elevenlabs"
    let key: String
    let model: String

    public func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        let flac = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")
        defer { try? FileManager.default.removeItem(at: flac) }
        try AudioPrep.speechFLAC(from: audio, to: flac)
        var form = HTTP.Multipart()
        form.field("model_id", model)
        form.field("timestamps_granularity", "word")
        if let language { form.field("language_code", language) }
        form.file("file", filename: "audio.flac", type: "audio/flac", url: flac)
        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!)
        req.httpMethod = "POST"; req.timeoutInterval = 900
        req.setValue(key, forHTTPHeaderField: "xi-api-key")
        let o = try HTTP.json(try await form.send(req, "ElevenLabs"))
        let words = (o["words"] as? [[String: Any]] ?? []).compactMap { w -> Transcript.Word? in
            guard (w["type"] as? String ?? "word") == "word", let t = w["text"] as? String,
                  let s = w["start"] as? Double, let e = w["end"] as? Double else { return nil }
            return .init(text: t, start: s, end: e)
        }
        return Transcript(provider: name, language: o["language_code"] as? String, durationSeconds: words.last?.end,
                          source: audio.lastPathComponent, text: o["text"] as? String ?? "", words: words)
    }
}

// MARK: - Google Cloud Speech-to-Text

/// v1 long-running recognition with inline audio (≤ 10 MB per request, so 4-minute chunks) and an API key.
public struct GoogleSpeechTranscriber: TranscriptionProvider {
    public let name = "google"
    let key: String
    let model: String

    /// The key goes in a header, never in the URL (?key=…): a failed request's URL is printed in NSError text,
    /// which is stored as the take's status and returned over MCP.
    static func request(_ path: String, key: String) -> URLRequest {
        var req = URLRequest(url: URL(string: "https://speech.googleapis.com/v1/" + path)!)
        req.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        return req
    }

    public func transcribe(_ audio: URL, language: String?) async throws -> Transcript {
        // Google wants a full BCP-47 tag: "en" → this Mac's region ("en-CA").
        let current = Locale.current
        var tag = language ?? current.language.languageCode?.identifier ?? "en"
        if !tag.contains("-"), tag == current.language.languageCode?.identifier, let region = current.region?.identifier { tag += "-\(region)" }
        if !tag.contains("-") { tag += tag == "en" ? "-US" : "" }
        let lang = tag
        return try await Chunked.transcribe(audio, chunkSeconds: 240, name: name) { chunk in
            var req = Self.request("speech:longrunningrecognize", key: key)
            req.httpMethod = "POST"; req.timeoutInterval = 300
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "config": ["encoding": "FLAC", "sampleRateHertz": 16_000, "languageCode": lang, "model": model,
                           "enableWordTimeOffsets": true, "enableAutomaticPunctuation": true],
                "audio": ["content": try Data(contentsOf: chunk).base64EncodedString()],
            ])
            guard let op = try HTTP.json(try await HTTP.send(req, "Google Speech"))["name"] as? String else {
                throw SnatchError.writer("Google Speech: no operation")
            }
            // The operation name comes from the server: keep it one path component.
            let poll = Self.request("operations/" + (op.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? "-"), key: key)
            // A chunk is at most 4 minutes of audio.
            return try await Poll.until("Google Speech", every: 2, deadline: 900) {
                let o = try HTTP.json(try await HTTP.send(poll, "Google Speech"))
                if let err = o["error"] as? [String: Any] { throw SnatchError.writer("Google Speech: \(err["message"] as? String ?? "failed")") }
                // A running operation has its name and no "done"; anything else is not an operation.
                guard o["done"] as? Bool == true else { return o["name"] is String ? .pending : .unknown("(no operation in the response)") }
                let results = (o["response"] as? [String: Any])?["results"] as? [[String: Any]] ?? []
                var text: [String] = [], words: [Transcript.Word] = []
                func secs(_ v: Any?) -> Double { (v as? String).flatMap { Double($0.replacingOccurrences(of: "s", with: "")) } ?? 0 }
                for r in results {
                    guard let alt = (r["alternatives"] as? [[String: Any]])?.first else { continue }
                    text.append((alt["transcript"] as? String ?? "").trimmingCharacters(in: .whitespaces))
                    words += (alt["words"] as? [[String: Any]] ?? []).compactMap { w in
                        guard let t = w["word"] as? String else { return nil }
                        return .init(text: t, start: secs(w["startTime"]), end: secs(w["endTime"]))
                    }
                }
                return .done((text.joined(separator: " "), words, lang))
            }
        }
    }
}
