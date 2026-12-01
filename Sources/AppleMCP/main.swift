import EventKit
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

// MARK: Options

var host = ProcessInfo.processInfo.environment["APPLE_MCP_HOST"] ?? "127.0.0.1"
var port = UInt16(ProcessInfo.processInfo.environment["APPLE_MCP_PORT"] ?? "") ?? 3030
var rotate = false

var argv = CommandLine.arguments.dropFirst().makeIterator()
while let arg = argv.next() {
    switch arg {
    case "--host":
        guard let v = argv.next() else { fail("--host needs a value") }
        host = v
    case "--port":
        guard let v = argv.next(), let p = UInt16(v) else { fail("--port needs a number") }
        port = p
    case "--rotate-token": rotate = true
    case "-h", "--help":
        print("""
        apple-mcp \(MCPServer.version) — read-only MCP server for Apple Calendar & Reminders

        Usage: apple-mcp [--host 127.0.0.1] [--port 3030] [--rotate-token]

          --host          Interface to bind (env APPLE_MCP_HOST, default 127.0.0.1)
          --port          Port to listen on (env APPLE_MCP_PORT, default 3030)
          --rotate-token  Replace the stored bearer token with a new one
        """)
        exit(0)
    default: fail("unknown argument \(arg) (see --help)")
    }
}

// MARK: Startup

let token: String
let created: Bool
do {
    (token, created) = try TokenStore.loadOrCreate(rotate: rotate)
} catch {
    fail("could not load or create token at \(TokenStore.file.path): \(error)")
}
let data = AppleData()
let mcp = MCPServer(data: data)

let server: HTTPServer
do {
    server = try HTTPServer(host: host, port: port) { req in
        let res = await mcp.handle(req, token: token)
        FileHandle.standardError.write(Data("\(req.method) \(req.path) → \(res.status)\n".utf8))
        return res
    }
} catch {
    fail("\(error)")
}

Task {
    // Ask for permissions up front so the macOS prompt appears at launch, not mid-request.
    await data.requestAccess(.event)
    await data.requestAccess(.reminder)

    server.start(onReady: {
        print("""
        apple-mcp \(MCPServer.version) listening on http://\(host):\(port)/mcp
          Calendars: \(data.accessStatus(.event))
          Reminders: \(data.accessStatus(.reminder))
          Token (\(created ? "new" : "stored") in \(TokenStore.file.path)):
            \(token)
          Header:  Authorization: Bearer \(token)
        """)
    }, onFailure: { error in
        fail("listener failed: \(error)")
    })
}

dispatchMain()
