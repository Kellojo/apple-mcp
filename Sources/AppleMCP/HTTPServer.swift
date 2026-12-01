import Foundation
import Network

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]  // lowercased keys
    let body: Data
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()

    static func json(_ object: Any, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data()
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    static func text(_ text: String, status: Int, headers: [String: String] = [:]) -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "text/plain; charset=utf-8"
        return HTTPResponse(status: status, headers: h, body: Data(text.utf8))
    }
}

/// Minimal HTTP/1.1 server: one request per connection, Content-Length bodies only.
final class HTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "apple-mcp.http", attributes: .concurrent)
    private let handler: (HTTPRequest) async -> HTTPResponse
    private static let maxRequestSize = 1 << 20  // 1 MiB

    init(host: String, port: UInt16, handler: @escaping (HTTPRequest) async -> HTTPResponse) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "apple-mcp", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        self.listener = try NWListener(using: params)
        self.handler = handler
    }

    func start(onReady: @escaping () -> Void, onFailure: @escaping (Error) -> Void) {
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: onReady()
            case .failed(let error): onFailure(error)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }

            if buf.count > Self.maxRequestSize {
                self.send(.text("Request too large", status: 413), on: conn)
                return
            }
            switch Self.parse(buf) {
            case .complete(let request):
                Task {
                    let response = await self.handler(request)
                    self.send(response, on: conn)
                }
            case .invalid(let status, let message):
                self.send(.text(message, status: status), on: conn)
            case .incomplete:
                if error != nil || isComplete {
                    conn.cancel()
                } else {
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, on conn: NWConnection) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(response.body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private enum ParseResult {
        case complete(HTTPRequest)
        case incomplete
        case invalid(Int, String)
    }

    private static func parse(_ data: Data) -> ParseResult {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let headText = String(data: data[data.startIndex..<sep.lowerBound], encoding: .utf8) else {
            return .invalid(400, "Bad request")
        }
        var lines = headText.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3 else { return .invalid(400, "Bad request line") }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        if let te = headers["transfer-encoding"], te.lowercased() != "identity" {
            return .invalid(411, "Chunked bodies are not supported; send Content-Length")
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid(400, "Bad Content-Length") }

        let bodyStart = sep.upperBound
        let available = data.distance(from: bodyStart, to: data.endIndex)
        guard available >= length else { return .incomplete }
        let body = data[bodyStart..<data.index(bodyStart, offsetBy: length)]

        let rawPath = String(requestLine[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath
        return .complete(HTTPRequest(method: String(requestLine[0]).uppercased(), path: path, headers: headers, body: Data(body)))
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        default: return "Status"
        }
    }
}
