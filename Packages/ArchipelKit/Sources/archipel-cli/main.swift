import ControlKit
import Foundation

// A closed pipe, as in `archipel worktree list | head -1`, should end the write and not the process.
signal(SIGPIPE, SIG_IGN)

/// $PWD keeps the path the user typed, symlinks included, so prefer it when it names the same
/// directory as the real working directory.
func currentDirectory() -> String {
    var real = [CChar](repeating: 0, count: Int(PATH_MAX))
    let actual = getcwd(&real, real.count) != nil ? String(decoding: real.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : "/"
    guard let shell = ProcessInfo.processInfo.environment["PWD"], shell.hasPrefix("/") else { return actual }
    var a = stat(), b = stat()
    guard stat(shell, &a) == 0, stat(actual, &b) == 0, a.st_dev == b.st_dev, a.st_ino == b.st_ino else { return actual }
    return shell
}

func write(_ text: String, to descriptor: Int32) {
    var bytes = Array(text.utf8)[...]
    while !bytes.isEmpty {
        let written = bytes.withUnsafeBytes { Foundation.write(descriptor, $0.baseAddress, $0.count) }
        if written < 0 {
            if errno == EINTR { continue }
            return
        }
        bytes = bytes.dropFirst(written)
    }
}

/// The version of the app this command sits in. By way of the real path, since what is on the PATH is
/// usually a link.
func appVersion() -> String? {
    var folder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
    while let current = folder, current.path != "/" {
        if current.pathExtension == "app" {
            return Bundle(url: current)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        }
        folder = current.deletingLastPathComponent()
    }
    return nil
}

#if UITESTS
let supportFolder = "Archipel UI Tests"
#elseif DEBUG
let supportFolder = "Archipel Dev"
#else
let supportFolder = "Archipel"
#endif

let environment = ProcessInfo.processInfo.environment
let outcome = CommandRunner.run(CommandRunEnvironment(
    arguments: Array(CommandLine.arguments.dropFirst()),
    workingDirectory: currentDirectory(),
    // $HOME first, as the agents do when they look for the skills this installs.
    homeDirectory: environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path,
    environment: environment,
    supportFolder: supportFolder,
    appVersion: appVersion(),
    readStandardInput: {
        if isatty(STDIN_FILENO) != 0 {
            throw UsageError("--prompt - reads standard input, but it is a terminal. Pipe the prompt in or use a heredoc.")
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else {
            throw UsageError("the prompt on standard input is not valid UTF-8")
        }
        return text
    },
    pathKind: { path in
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return .missing }
        return isDirectory.boolValue ? .directory : .file
    },
    send: { try ControlClient.send($0, to: $1) }
))
write(outcome.stdout, to: STDOUT_FILENO)
write(outcome.stderr, to: STDERR_FILENO)
exit(outcome.exitCode)
