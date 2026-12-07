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
var noMail = false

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
    case "--read-only": Tools.writeEnabled = false
    case "--no-maps": Tools.mapsEnabled = false
    case "--no-calendar": Tools.calendarEnabled = false
    case "--no-reminders": Tools.remindersEnabled = false
    case "--no-mail": noMail = true
    case "--mail": Tools.mailEnabled = true
    case "--mail-write": Tools.mailEnabled = true; MailTools.writeEnabled = true
    case "--mail-codes": Tools.mailEnabled = true; Mail.codesEnabled = true
    case "--mail-accounts":
        guard let v = argv.next() else { fail("--mail-accounts needs a comma-separated list") }
        Mail.allowedAccounts = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Tools.mailEnabled = true
    case "-h", "--help":
        print("""
        apple-mcp \(MCPServer.version) — MCP server for Apple Calendar, Reminders, Maps & Mail

        Usage: apple-mcp [--host 127.0.0.1] [--port 3030] [--read-only] [--no-maps] [--no-calendar] [--no-reminders] [--mail] [--mail-accounts a,b] [--mail-write] [--mail-codes] [--rotate-token]

          --host          Interface to bind (env APPLE_MCP_HOST, default 127.0.0.1)
          --port          Port to listen on (env APPLE_MCP_PORT, default 3030)
          --read-only     Only expose the list_* tools (no create/update/delete)
          --no-maps       Leave out the Apple Maps tools and location lookups (nothing is sent to Apple Maps)
          --no-calendar   Leave out the Calendar tools
          --no-reminders  Leave out the Reminders tools
          --no-mail       Leave out the Mail tools even if other --mail flags are given
          --mail          Add read-only Apple Mail tools (scripts Mail.app; macOS asks for Automation access)
          --mail-accounts Only these Mail accounts (names or email addresses, comma-separated); implies --mail
          --mail-write    Add create_draft, update_mail and undo_mail_update (no send tool exists); implies --mail
          --mail-codes    Show codes and links in security mail and add get_verification_code; implies --mail
          --rotate-token  Replace the stored bearer token with a new one
        """)
        exit(0)
    default: fail("unknown argument \(arg) (see --help)")
    }
}

// --no-mail wins over the other mail flags, so the menu bar switch can turn mail off and back on
// without losing --mail-accounts, --mail-write or --mail-codes.
if noMail { Tools.mailEnabled = false }

// MARK: Startup

let token: String
let created: Bool
do {
    (token, created) = try TokenStore.loadOrCreate(rotate: rotate)
} catch {
    fail("could not load or create token at \(TokenStore.file.path): \(error)")
}
let data = AppleData()
let mcp = MCPServer(data: data, host: host, port: port)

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

server.start(onReady: {
    print("""
    apple-mcp \(MCPServer.version) listening on http://\(host):\(port)/mcp (\(Tools.writeEnabled ? "read/write" : "read-only")\(Tools.calendarEnabled ? ", calendar" : "")\(Tools.remindersEnabled ? ", reminders" : "")\(Tools.mapsEnabled ? ", maps" : "")\(Tools.mailEnabled ? ", mail" : ""))
      Token (\(created ? "new" : "stored")): \(TokenStore.masked(token))
        Full token: \(TokenStore.file.path) (or "Copy Token" in the menu bar app)
    """)
    // Ask for permissions right away (without blocking the listener) so the macOS
    // prompts appear at launch rather than on the first request.
    if Tools.mailEnabled { Task { await Tools.mail.warmUp() } }
    Task {
        if Tools.calendarEnabled {
            await data.requestAccess(.event)
            print("  Calendars: \(data.accessStatus(.event))")
        }
        if Tools.remindersEnabled {
            await data.requestAccess(.reminder)
            print("  Reminders: \(data.accessStatus(.reminder))")
        }
    }
}, onFailure: { error in
    fail("listener failed: \(error)")
})

// launchd stops the agent with SIGTERM (restart, Local network switch, logout): save the stats first.
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let shutdownSignals = [SIGTERM, SIGINT].map { sig in
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        Stats.shared.save()
        exit(0)
    }
    source.resume()
    return source
}

dispatchMain()
