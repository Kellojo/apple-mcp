// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "apple-mcp",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "apple-mcp",
            path: "Sources/AppleMCP",
            exclude: ["Info.plist"],
            linkerSettings: [
                // Embed Info.plist so macOS shows proper privacy prompts for Calendar/Reminders.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/AppleMCP/Info.plist",
                ])
            ]
        )
    ]
)
