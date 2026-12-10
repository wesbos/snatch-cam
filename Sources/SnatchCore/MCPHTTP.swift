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

    /// The running app's endpoint, if its process is alive.
    public static func running() -> MCPEndpoint? {
        guard let d = try? Data(contentsOf: url), let e = try? JSONDecoder().decode(MCPEndpoint.self, from: d) else { return nil }
        guard kill(e.pid, 0) == 0 else { return nil }
        return e
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
        // The token is a credential: owner-only.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.url.path)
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
        if advertised { try? FileManager.default.removeItem(at: MCPEndpoint.url) }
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
        guard let msg = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { Self.send(c, "400 Bad Request", nil); return }
        Task {
            if let reply = await self.mcp.handle(msg), let data = try? JSONSerialization.data(withJSONObject: reply) {
                Self.send(c, "200 OK", data)
            } else {
                Self.send(c, "202 Accepted", nil)
            }
        }
    }
}

/// `snatch mcp` when the app is running: relays newline-delimited JSON-RPC from stdin to the app and back.
public enum MCPRelay {
    public static func run(to e: MCPEndpoint) async {
        let url = URL(string: "http://127.0.0.1:\(e.port)/mcp")!
        do {
            for try await line in FileHandle.standardInput.bytes.lines where !line.isEmpty {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 600
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("Bearer \(e.token)", forHTTPHeaderField: "Authorization")
                req.httpBody = Data(line.utf8)
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    if (resp as? HTTPURLResponse)?.statusCode == 200 {
                        FileHandle.standardOutput.write(data + Data([0x0A]))
                    }
                } catch {
                    // The app went away mid-session: answer the request so the client doesn't hang.
                    if let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = obj["id"] {
                        let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "Snatch Cam app is not reachable: \(error.localizedDescription)"]]
                        if let d = try? JSONSerialization.data(withJSONObject: reply) { FileHandle.standardOutput.write(d + Data([0x0A])) }
                    }
                }
            }
        } catch {}
    }
}
