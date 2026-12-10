import Foundation
import Network

/// Where a running Snatch Cam app advertises its MCP endpoint, so `snatch mcp` can relay to it instead of opening devices
/// itself (two engines would fight over the camera).
public struct MCPEndpoint: Codable, Sendable {
    public var port: UInt16
    public var token: String
    public var pid: Int32

    static var url: URL {
        let home = ProcessInfo.processInfo.environment["SNATCH_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Snatch Cam")
        return home.appendingPathComponent("mcp-endpoint.json")
    }

    static func stored(at url: URL = url) -> MCPEndpoint? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(MCPEndpoint.self, from: $0) }
    }

    /// The advertised endpoint, if its process is alive. After a crash the file stays and the pid can be reused, so
    /// this is only a first look: `reachable()` asks the endpoint itself.
    public static func running() -> MCPEndpoint? {
        guard let e = stored(), kill(e.pid, 0) == 0 else { return nil }
        return e
    }

    /// The running app's endpoint, proven by an authenticated ping.
    public static func reachable() async -> MCPEndpoint? {
        guard let e = running() else { return nil }
        var ping = e.request(Data(#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#.utf8))
        ping.timeoutInterval = 3
        return ((try? await URLSession.shared.data(for: ping))?.1 as? HTTPURLResponse)?.statusCode == 200 ? e : nil
    }

    func request(_ body: Data) -> URLRequest {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = body
        return req
    }

    func save(to url: URL = url) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The token is a credential: the file is born owner-only next to its final place and renamed over it, so it
        // never exists with wider permissions, not even for a moment.
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".mcp-endpoint-\(getpid())-\(UUID().uuidString.prefix(8))")
        let data = try JSONEncoder().encode(self)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw SnatchError.capture("could not create \(tmp.path): \(String(cString: strerror(errno)))") }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
        close(fd)
        guard written == data.count, rename(tmp.path, url.path) == 0 else {
            unlink(tmp.path)
            throw SnatchError.capture("could not write \(url.path): \(String(cString: strerror(errno)))")
        }
    }
}

/// One HTTP request, read as its bytes arrive. Anything on this Mac can connect to the loopback port, so nothing here
/// trusts the sender: the headers and the body are capped, and the method and the bearer token are checked as soon as
/// the headers are complete, before a single body byte is kept or the Content-Length is used.
struct MCPHTTPRequest {
    static let maxHeaderBytes = 16 << 10
    static let maxBodyBytes = 4 << 20

    enum Progress: Equatable {
        case needMore
        case ready(Data)
        /// Answer with this status line and close.
        case reject(String)
    }

    let token: String
    private var buf = Data()
    /// Bytes already searched for the blank line, so each chunk is scanned once.
    private var scanned = 0
    private var bodyStart: Int?
    private var length = 0

    init(token: String) { self.token = token }

    mutating func append(_ data: Data) -> Progress {
        buf.append(data)
        if bodyStart == nil {
            guard let end = buf.range(of: Data("\r\n\r\n".utf8), in: max(0, scanned - 3)..<buf.count), end.lowerBound <= Self.maxHeaderBytes else {
                scanned = buf.count
                return buf.count > Self.maxHeaderBytes ? .reject("431 Request Header Fields Too Large") : .needMore
            }
            let lines = String(decoding: buf[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for l in lines.dropFirst() {
                if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
            }
            guard lines[0].hasPrefix("POST ") else { return .reject("405 Method Not Allowed") }
            // Browsers put Origin on every cross-site POST; agents and `snatch mcp` never send it. A web page has no
            // business here even with a token.
            guard headers["origin"] == nil else { return .reject("403 Forbidden") }
            guard headers["authorization"] == "Bearer \(token)" else { return .reject("401 Unauthorized") }
            guard headers["transfer-encoding"] == nil, let declared = headers["content-length"] else { return .reject("411 Length Required") }
            // A negative length used to reach `prefix(_:)` and trap the app.
            guard let n = Int(declared), n >= 0 else { return .reject("400 Bad Request") }
            guard n <= Self.maxBodyBytes else { return .reject("413 Content Too Large") }
            length = n
            bodyStart = end.upperBound
        }
        guard let bodyStart, buf.count - bodyStart >= length else { return .needMore }
        return .ready(buf.subdata(in: bodyStart..<bodyStart + length))
    }
}

/// MCP over HTTP on 127.0.0.1 (JSON request → JSON response; the subset of Streamable HTTP agents need).
/// Requests must carry `Authorization: Bearer <token>` from the endpoint file.
public final class MCPHTTPServer: @unchecked Sendable {
    let mcp: MCPServer
    let token = UUID().uuidString + UUID().uuidString
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mcp.http")
    public private(set) var port: UInt16 = 0
    private var advertised = false

    /// A client gets this long to send its whole request; after that the connection only waits for the tool's answer.
    static let readSeconds = 10.0
    /// Connections still sending their request. More than this at once is not an agent.
    static let maxReading = 16
    private var reading = 0   // `queue` only
    private final class Connection {
        var request: MCPHTTPRequest
        var reading = true
        init(token: String) { request = MCPHTTPRequest(token: token) }
    }

    public init(mcp: MCPServer) { self.mcp = mcp }

    /// `advertise: false` keeps the endpoint file untouched (tests must not replace a running app's).
    public func start(advertise: Bool = true) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        guard let p = l.port?.rawValue else { throw SnatchError.capture("MCP listener did not start") }
        listener = l
        port = p
        if advertise { try MCPEndpoint(port: p, token: token, pid: getpid()).save(); advertised = true }
    }

    public func stop() {
        listener?.cancel()
        // Another app instance may have replaced the file with its own endpoint: only ours is removed.
        if advertised, MCPEndpoint.stored()?.token == token { try? FileManager.default.removeItem(at: MCPEndpoint.url) }
    }

    private func serve(_ c: NWConnection) {
        guard reading < Self.maxReading else { c.cancel(); return }
        reading += 1
        let conn = Connection(token: token)
        c.start(queue: queue)
        // A client that connects and then says nothing (or trickles bytes) is dropped.
        queue.asyncAfter(deadline: .now() + Self.readSeconds) { [weak self] in
            if conn.reading { self?.doneReading(conn); c.cancel() }
        }
        receive(c, conn)
    }

    private func doneReading(_ conn: Connection) {
        guard conn.reading else { return }
        conn.reading = false
        reading -= 1
    }

    /// Reads one HTTP request (headers + Content-Length body), answers, closes.
    private func receive(_ c: NWConnection, _ conn: Connection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, done, err in
            guard let self else { c.cancel(); return }
            guard conn.reading else { return }   // the deadline got there first
            switch conn.request.append(data ?? Data()) {
            case .ready(let body):
                self.doneReading(conn)
                self.respond(c, body: body)
            case .reject(let status):
                self.doneReading(conn)
                Self.send(c, status, nil)
            case .needMore:
                if done || err != nil { self.doneReading(conn); c.cancel(); return }
                self.receive(c, conn)
            }
        }
    }

    private static func send(_ c: NWConnection, _ status: String, _ json: Data?) {
        var head = "HTTP/1.1 \(status)\r\nContent-Length: \(json?.count ?? 0)\r\nConnection: close\r\n"
        if json != nil { head += "Content-Type: application/json\r\n" }
        var out = Data((head + "\r\n").utf8)
        if let json { out.append(json) }
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    private func respond(_ c: NWConnection, body: Data) {
        // Each request in its own task, so a long tool call doesn't hold up get_status or stop_recording.
        Task {
            if let reply = await self.mcp.handle(data: body), let data = try? JSONSerialization.data(withJSONObject: reply) {
                Self.send(c, "200 OK", data)
            } else {
                Self.send(c, "202 Accepted", nil)
            }
        }
    }
}

/// `snatch mcp` when the app is running: relays newline-delimited JSON-RPC from stdin to the app and back.
public enum MCPRelay {
    /// A tool such as transcribe_take sends nothing until it is done, and URLSession's timeout is an idle timeout: it
    /// has to outlast the longest call. A quit or crashed app closes the socket, which fails at once, not after this.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6 * 3600
        c.httpMaximumConnectionsPerHost = 32   // requests overlap; the default of 6 would queue behind slow ones
        return URLSession(configuration: c)
    }()

    public static func run(to first: MCPEndpoint) async {
        let endpoint = Locked(first)
        let out = Locked(FileHandle.standardOutput)
        await withDiscardingTaskGroup { group in
            do {
                for try await line in FileHandle.standardInput.bytes.lines where !line.allSatisfy(\.isWhitespace) {
                    // One task per line: the agent can ask for status or stop while a long call is still running.
                    group.addTask {
                        if let reply = await forward(Data(line.utf8), endpoint) { out.mutate { $0.write(reply + Data([0x0A])) } }
                    }
                }
            } catch {}
        }
    }

    /// Sends one message to the app. Returns the line to print: the app's reply, or an error for the same request id
    /// when there is none, so the client never waits on an answer that will not come. nil for notifications.
    static func forward(_ body: Data, _ endpoint: Locked<MCPEndpoint>, refresh: () -> MCPEndpoint? = MCPEndpoint.running) async -> Data? {
        var e = endpoint.value
        var failure = ""
        for attempt in 0..<2 {
            var neverAccepted = false
            do {
                let (data, resp) = try await session.data(for: e.request(body))
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return data }
                if status == 202 { return nil }
                failure = "Snatch Cam refused the request (HTTP \(status))"
                neverAccepted = status == 401
            } catch {
                failure = "Snatch Cam app is not reachable: \(error.localizedDescription)"
                neverAccepted = (error as? URLError)?.code == .cannotConnectToHost
            }
            // The app was restarted since this relay read its endpoint: it has a new port and token. Only a request the
            // old endpoint never took is sent again.
            guard attempt == 0, neverAccepted, let fresh = refresh(), fresh.port != e.port || fresh.token != e.token else { break }
            endpoint.mutate { $0 = fresh }
            e = fresh
        }
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let id = obj["id"] else { return nil }
        return try? JSONSerialization.data(withJSONObject: MCPServer.rpcError(id: id, -32000, failure))
    }
}
