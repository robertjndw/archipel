import Foundation
import Testing
import TestSupport
@testable import RemoteClaudeKit

/// The same checks against Linux, with GNU's tools and with busybox. Needs Docker and only runs when
/// asked for, since it loads images: `ARCHIPEL_CONTAINER_TESTS=1 swift test --filter ContainerTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ARCHIPEL_CONTAINER_TESTS"] == "1"))
struct ContainerTests {
    static let docker = ["/usr/local/bin/docker", "/opt/homebrew/bin/docker"].first(where: FileManager.default.isExecutableFile) ?? "docker"

    @Test(arguments: [
        ("debian:stable-slim", "apt-get update -qq && apt-get install -qq -y git >/dev/null 2>&1", "/bin/bash"),
        ("alpine:3", "apk add -q git", "/bin/sh"),
        // Neither git nor bash.
        ("busybox:stable", "true", "/bin/sh"),
    ])
    func `tools behave the same on Linux`(image: String, setup: String, shell: String) async throws {
        let name = "archipel-lc-" + UUID().uuidString.prefix(8).lowercased()
        func docker(_ arguments: String...) async throws {
            let output = try await runProcess(URL(filePath: Self.docker), arguments)
            try #require(output.status == 0, "\(arguments): \(String(decoding: output.stderr, as: UTF8.self))")
        }
        try await docker("run", "-d", "--rm", "--init", "--name", name, image, "sleep", "600")
        do {
            try await docker("exec", name, "sh", "-c", setup + "; mkdir -p '/work/my project'; adduser -D dev 2>/dev/null || useradd -m dev; chown dev '/work/my project'")
            // Docker starts a command in no group of its own, unlike the helper.
            let commands = LocalCommands(prefix: [Self.docker, "exec", "-i", "-u", "dev", "-e", "SHELL=\(shell)", name, "setsid"], environment: ["HOME": NSHomeDirectory()])
            try await checkTools(on: commands, in: "/work/my project")
        } catch {
            try? await docker("rm", "-f", name)
            throw error
        }
        try await docker("rm", "-f", name)
    }
}
