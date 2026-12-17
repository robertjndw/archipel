import Foundation
import XCTest

/// What one run of the `archipel` command printed and returned.
struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    /// The output of a run with `--json`, which is the result as one object.
    func json(file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(stdout.utf8))
        return try XCTUnwrap(object as? [String: Any], "The output is not a JSON object: \(stdout)", file: file, line: line)
    }
}

extension Dictionary where Key == String, Value == Any {
    func string(_ keys: String...) -> String? {
        var value: Any? = self
        for key in keys { value = (value as? [String: Any])?[key] }
        return value as? String
    }

    func objects(_ key: String) -> [[String: Any]] {
        self[key] as? [[String: Any]] ?? []
    }
}

extension ArchipelUITestCase {
    /// Runs the embedded command against the sandbox's control socket, from `folder`, the way an
    /// agent in a terminal of that worktree would.
    ///
    /// Output goes to files and not pipes, so a command that prints more than a pipe holds cannot
    /// stall, and the wait pumps the run loop like the other helpers do.
    @discardableResult
    func archipel(
        _ arguments: [String],
        in folder: URL,
        input: String? = nil,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> CommandResult {
        let scratch = sandbox.root.appending(path: "cli-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let stdoutFile = scratch.appending(path: "out")
        let stderrFile = scratch.appending(path: "err")
        FileManager.default.createFile(atPath: stdoutFile.path, contents: nil)
        FileManager.default.createFile(atPath: stderrFile.path, contents: nil)

        let process = Process()
        process.executableURL = commandLineTool
        process.arguments = arguments
        process.currentDirectoryURL = folder
        // PWD is how the command learns the path the shell used, symlinks included.
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": sandbox.home.path,
            "PWD": folder.path,
            "ARCHIPEL_CONTROL_SOCKET": sandbox.support.appending(path: "control.sock").path,
        ]
        if let input {
            let inputFile = scratch.appending(path: "in")
            try input.write(to: inputFile, atomically: true, encoding: .utf8)
            process.standardInput = try FileHandle(forReadingFrom: inputFile)
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = try FileHandle(forWritingTo: stdoutFile)
        process.standardError = try FileHandle(forWritingTo: stderrFile)
        try process.run()

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        if process.isRunning {
            process.terminate()
            XCTFail("archipel \(arguments.joined(separator: " ")) did not finish in \(Int(timeout)) seconds.", file: file, line: line)
        }
        process.waitUntilExit()
        return CommandResult(
            exitCode: process.terminationStatus,
            stdout: (try? String(contentsOf: stdoutFile, encoding: .utf8)) ?? "",
            stderr: (try? String(contentsOf: stderrFile, encoding: .utf8)) ?? ""
        )
    }
}

/// Where a stand-in agent wrote down how it was started.
struct PromptAgentRecord {
    let directory: URL

    /// The last argument the agent got, which is where the app puts a prompt. Nil before it started.
    var lastArgument: String? {
        try? String(contentsOf: directory.appending(path: "last-argument"), encoding: .utf8)
    }

    /// The folder it ran in, with the slash the terminal adds taken off.
    var workingDirectory: String? {
        (try? String(contentsOf: directory.appending(path: "cwd"), encoding: .utf8))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
    }
}

extension Sandbox {
    /// An agent that keeps its last argument exactly as it got it. The recording stub of
    /// AgentSupport writes one argument per line, which cannot tell a prompt of several lines from
    /// several arguments.
    func installPromptAgentStub(named name: String) throws -> PromptAgentRecord {
        let record = PromptAgentRecord(directory: root.appending(path: "\(name)-prompt", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: record.directory, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            last=
            for argument in "$@"; do last=$argument; done
            printf '%s' "$PWD" > '\(record.directory.path)/cwd'
            printf '%s' "$last" > '\(record.directory.path)/last-argument'
            while :; do sleep 1; done

            """
        let executable = bin.appending(path: name)
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return record
    }
}
