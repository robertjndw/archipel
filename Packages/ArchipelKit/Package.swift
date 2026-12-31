// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ArchipelKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ArchipelCore", targets: ["ArchipelCore"]),
        .library(name: "AgentKit", targets: ["AgentKit"]),
        .library(name: "GitKit", targets: ["GitKit"]),
        .library(name: "ACPKit", targets: ["ACPKit"]),
        .library(name: "InspectorUI", targets: ["InspectorUI"]),
        .library(name: "EditorUI", targets: ["EditorUI"]),
        .library(name: "ChatUI", targets: ["ChatUI"]),
        .library(name: "SuggestionKit", targets: ["SuggestionKit"]),
        .library(name: "UISupport", targets: ["UISupport"]),
        .library(name: "ControlKit", targets: ["ControlKit"]),
        .library(name: "SandboxKit", targets: ["SandboxKit"]),
        .library(name: "RemoteFolderKit", targets: ["RemoteFolderKit"]),
        .library(name: "RemoteKit", targets: ["RemoteKit"]),
        .library(name: "RemoteClaudeKit", targets: ["RemoteClaudeKit"]),
        .executable(name: "archipel-hook", targets: ["archipel-hook"]),
        .executable(name: "archipel-cli", targets: ["archipel-cli"]),
        .executable(name: "archipel-askpass", targets: ["archipel-askpass"]),
        .executable(name: "archipel-relay", targets: ["archipel-relay"]),
    ],
    dependencies: [
        // highlight.js 11 grammars; EditorUI runs its script directly to get token scopes.
        .package(url: "https://github.com/smittytone/HighlighterSwift.git", exact: "4.0.0"),
        // CommonMark plus GitHub's extensions (tables, task lists, strikethrough) for the Markdown preview.
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.9.0"),
        // What swift-markdown parses with, to look at a document before it does.
        .package(url: "https://github.com/swiftlang/swift-cmark.git", exact: "0.9.0"),
    ],
    targets: [
        // How a folder on another machine is written as a URL, the error for code that needs it on
        // this Mac, and the way to run a command over there. No other target, so everything that
        // touches the disk can check.
        .target(name: "RemoteFolderKit"),
        .target(name: "ArchipelCore", dependencies: ["RemoteFolderKit"]),
        .target(name: "AgentKit", dependencies: ["ArchipelCore", "RemoteFolderKit", "SandboxKit"]),
        .target(name: "GitKit", dependencies: ["RemoteFolderKit"]),
        // The worktree boundary: Seatbelt profiles that let an agent write only to its worktree,
        // its repository's git directory and a few more paths. Also closed profiles, which allow
        // nothing that is not listed. No other target and no git calls.
        .target(name: "SandboxKit"),
        // The Agent Client Protocol client: wire types, the connection to an agent process, and
        // the registry its adapter programs are installed from, on this Mac or another machine. No UI.
        .target(name: "ACPKit", dependencies: ["RemoteFolderKit"]),
        // Short text suggestions (branch names, commit messages, titles) from a small language model.
        // No other target, so the app, the inspector and the tests can all reach it.
        .target(name: "SuggestionKit"),
        // SwiftUI helpers shared by the inspector, the editor, the chat and the app.
        .target(name: "UISupport", dependencies: ["RemoteFolderKit"]),
        .target(name: "InspectorUI", dependencies: ["GitKit", "RemoteFolderKit", "UISupport"]),
        .target(
            name: "EditorUI",
            dependencies: [
                "GitKit",
                "RemoteFolderKit",
                "UISupport",
                .product(name: "Highlighter", package: "HighlighterSwift"),
                .product(name: "Markdown", package: "swift-markdown"),
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
            ]
        ),
        // The native chat: one conversation with an agent over ACP, and how its process is launched, here
        // or on another machine.
        .target(name: "ChatUI", dependencies: ["ACPKit", "AgentKit", "ArchipelCore", "EditorUI", "GitKit", "RemoteFolderKit", "RemoteKit", "UISupport"]),
        // Manual verification harness; see Sources/editor-demo/main.swift for usage.
        .executableTarget(name: "editor-demo", dependencies: ["EditorUI"]),
        .executableTarget(name: "archipel-hook"),
        // The `archipel` command and the app's side of it: protocol, socket, argument parsing.
        .target(name: "ControlKit", dependencies: ["ArchipelCore", "RemoteFolderKit"]),
        // Installed as `archipel`. Built under that name, its module would be the app's on a disk
        // that ignores case.
        .executableTarget(name: "archipel-cli", dependencies: ["ControlKit"]),
        // The connection to another machine: ssh, installing the helper there, and the sessions and
        // commands it runs. ACPKit for its child process and because a remote agent is a transport.
        .target(name: "RemoteKit", dependencies: ["ACPKit", "RemoteFolderKit"]),
        // Claude on this Mac for a project on another machine: the tools that act there, and the launch
        // that leaves it no others. The connection comes in through a protocol, so RemoteKit is not
        // needed. ACPKit only for its JSON value.
        .target(name: "RemoteClaudeKit", dependencies: ["ACPKit", "RemoteFolderKit", "SandboxKit"]),
        // ssh starts this to ask for a password or a host key; it passes the question on to the app.
        .executableTarget(name: "archipel-askpass"),
        // Runs in the terminal that shows a session on another machine, as Ghostty only takes output
        // from a program; it passes on what the app sends.
        .executableTarget(name: "archipel-relay"),
        // Helpers shared by the test targets; see Tests/TestSupport.
        .target(name: "TestSupport", dependencies: ["ACPKit", "RemoteFolderKit"], path: "Tests/TestSupport"),
        .testTarget(name: "ArchipelCoreTests", dependencies: ["ArchipelCore", "RemoteFolderKit", "TestSupport"], resources: [.copy("Fixtures")]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit", "ControlKit", "SandboxKit", "RemoteFolderKit", "TestSupport"]),
        // The executable is a dependency so that it is built before the tests that run it.
        .testTarget(name: "ControlKitTests", dependencies: ["ControlKit", "archipel-cli", "RemoteFolderKit", "TestSupport"]),
        .testTarget(name: "GitKitTests", dependencies: ["GitKit", "RemoteFolderKit", "TestSupport"]),
        // Apart from the others, which have time limits: these start hundreds of processes, and SwiftPM
        // runs one target after the other.
        .testTarget(name: "GitKitRemoteTests", dependencies: ["GitKit", "RemoteFolderKit", "TestSupport"]),
        .testTarget(name: "SandboxKitTests", dependencies: ["SandboxKit", "TestSupport"]),
        .testTarget(name: "ACPKitTests", dependencies: ["ACPKit", "RemoteFolderKit", "TestSupport"], resources: [.copy("Fixtures")]),
        .testTarget(name: "RemoteFolderKitTests", dependencies: ["RemoteFolderKit", "TestSupport"]),
        // The executables are dependencies so that they are built before the tests that run them.
        .testTarget(name: "RemoteKitTests", dependencies: ["RemoteKit", "ACPKit", "ArchipelCore", "ChatUI", "RemoteFolderKit", "archipel-askpass", "archipel-relay", "TestSupport"], resources: [.copy("Fixtures")]),
        // The executable is a dependency so that it is built before the tests that run it.
        .testTarget(name: "RemoteClaudeKitTests", dependencies: ["RemoteClaudeKit", "ACPKit", "AgentKit", "RemoteFolderKit", "SandboxKit", "archipel-hook", "TestSupport"]),
        // The real agents; see AgentContractTests.swift. RemoteClaudeKit has the server for the stand-in APIs.
        .testTarget(name: "AgentContractTests", dependencies: ["AgentKit", "ACPKit", "ArchipelCore", "RemoteClaudeKit", "archipel-hook", "TestSupport"]),
        .testTarget(name: "UISupportTests", dependencies: ["TestSupport", "UISupport"]),
        .testTarget(name: "EditorUITests", dependencies: ["EditorUI", "RemoteFolderKit", "TestSupport"]),
        .testTarget(name: "InspectorUITests", dependencies: ["InspectorUI", "RemoteFolderKit", "TestSupport"]),
        // RemoteKit and its executable for the tests that install real adapters on a real machine.
        .testTarget(name: "ChatUITests", dependencies: ["ACPKit", "ChatUI", "RemoteFolderKit", "RemoteKit", "archipel-askpass", "TestSupport"]),
        // Apart for the same reason as GitKitRemoteTests.
        .testTarget(name: "ChatUIRemoteTests", dependencies: ["ACPKit", "AgentKit", "ArchipelCore", "ChatUI", "GitKit", "RemoteFolderKit", "RemoteKit", "archipel-askpass", "TestSupport"]),
        .testTarget(name: "SuggestionKitTests", dependencies: ["SuggestionKit"]),
    ],
    swiftLanguageModes: [.v6]
)
