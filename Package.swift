// swift-tools-version:5.10
import PackageDescription

/// Embeds an Info.plist into a command-line binary (bundle id, privacy strings, LSUIElement).
func embedInfoPlist(_ path: String) -> [LinkerSetting] {
    [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", path])]
}

let package = Package(
    name: "apple-mcp",
    platforms: [.macOS(.v14)],
    targets: [
        // The MCP server (needs Calendar/Reminders permission).
        .executableTarget(
            name: "apple-mcp",
            path: "Sources/AppleMCP",
            exclude: ["Info.plist"],
            linkerSettings: embedInfoPlist("Sources/AppleMCP/Info.plist")
        ),
        // Menu bar app: toggles the server's launchd agent and shows its /stats.
        .executableTarget(
            name: "apple-mcp-bar",
            path: "Sources/AppleMCPBar",
            exclude: ["Info.plist"],
            linkerSettings: embedInfoPlist("Sources/AppleMCPBar/Info.plist")
        ),
    ]
)
