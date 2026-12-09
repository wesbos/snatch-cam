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

/// MCP over HTTP on 127.0.0.1 (JSON request → JSON response; the subset of Streamable HTTP agents need).
/// Requests must carry `Authorization: Bearer <token>` from the endpoint file.
public final class MCPHTTPServer: @unchecked Sendable {
    let mcp: MCPServer
    let token = UUID().uuidString + UUID().uuidString
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mcp.http")
    public private(set) var port: UInt16 = 0

    public init(mcp: MCPServer) { self.mcp = mcp }

    public func start() throws {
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
        try MCPEndpoint(port: p, token: token, pid: getpid()).save()
    }

    public func stop() {
        listener?.cancel()
        try? FileManager.default.removeItem(at: MCPEndpoint.url)
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    /// Reads one HTTP request (headers + Content-Length body), answers, closes.
    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                var headers: [String: String] = [:]
                for l in lines.dropFirst() {
                    if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
                }
                let length = Int(headers["content-length"] ?? "0") ?? 0
                let body = buf[end.upperBound...]
                if body.count >= length {
                    self.respond(c, requestLine: lines.first ?? "", headers: headers, body: Data(body.prefix(length)))
                    return
                }
            }
            if done || err != nil { c.cancel(); return }
            self.receive(c, buffer: buf)
        }
    }

    private func respond(_ c: NWConnection, requestLine: String, headers: [String: String], body: Data) {
        func send(_ status: String, _ json: Data?) {
            var head = "HTTP/1.1 \(status)\r\nContent-Length: \(json?.count ?? 0)\r\nConnection: close\r\n"
            if json != nil { head += "Content-Type: application/json\r\n" }
            var out = Data((head + "\r\n").utf8)
            if let json { out.append(json) }
            c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
        }
        guard requestLine.hasPrefix("POST ") else { send("405 Method Not Allowed", nil); return }
        guard headers["authorization"] == "Bearer \(token)" else { send("401 Unauthorized", nil); return }
        guard let msg = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { send("400 Bad Request", nil); return }
        Task {
            if let reply = await self.mcp.handle(msg), let data = try? JSONSerialization.data(withJSONObject: reply) {
                send("200 OK", data)
            } else {
                send("202 Accepted", nil)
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
