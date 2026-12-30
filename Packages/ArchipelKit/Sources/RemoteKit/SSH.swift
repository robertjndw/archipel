import Foundation

/// How this Mac's own ssh is called, and what its failures mean.
struct SSH: Sendable {
    var executable = "/usr/bin/ssh"
    /// Put before our own options. Only tests set these, to stay away from the user's files.
    var extraArguments: [String] = []

    /// ssh takes the first value it sees for an option, and it reads the command line before the
    /// config files, so these win over the user's settings. Everything else in the config
    /// applies as usual: keys, ports, jump hosts, aliases.
    static let options: [String] = [
        // Someone with root over there could use the agent, the display, the ports or the Kerberos
        // ticket of this Mac.
        "ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes", "Tunnel=no", "GSSAPIDelegateCredentials=no",
        "PermitLocalCommand=no",
        // Our connection must not depend on another ssh, nor become one that others depend on.
        "ControlMaster=no", "ControlPath=none",
        // A terminal would change bytes on the way.
        "RequestTTY=no", "EscapeChar=none",
        // With a RemoteCommand in the config ssh refuses to run ours; "none" clears it. The other
        // three would keep our command from running or from reading its input.
        "RemoteCommand=none", "SessionType=default", "StdinNull=no", "ForkAfterAuthentication=no",
        // "accept-new" and "no" in the config would trust an unknown machine without asking.
        "StrictHostKeyChecking=ask",
        // Would turn every question into a failure.
        "BatchMode=no",
        // QUIET in the config would hide why it failed, and VERBOSE would bury it.
        "LogLevel=ERROR",
        // A terminal that is opened, or missed much, gets its scrollback again, close to a megabyte each.
        "Compression=yes",
        "ConnectTimeout=15", "ServerAliveInterval=15", "ServerAliveCountMax=3",
    ]

    /// `environment` is what the user's shell has. Only a few variables of it get to ssh.
    func launch(_ destination: SSHDestination, command: String, environment: [String: String], askpass: [String: String]) -> Launch {
        Launch(
            executable: executable,
            arguments: extraArguments + Self.options.flatMap { ["-o", $0] } + ["--", destination.text, command],
            environment: Self.environment(from: environment).merging(askpass) { _, new in new }
        )
    }

    /// The config can name variables to send along with `SendEnv`, with wildcards. What is not in
    /// here cannot be sent. The PATH is for proxy commands, the last two are where the keys are.
    static func environment(from all: [String: String]) -> [String: String] {
        var result = all.filter { ["HOME", "USER", "LOGNAME", "PATH", "SSH_AUTH_SOCK", "SSH_SK_PROVIDER"].contains($0.key) }
        result["PATH"] = result["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return result
    }

    /// What it means that ssh ended before our command ran. ssh has one exit status for everything,
    /// so its words are all there is. It does not translate them.
    static func failure(_ end: WireEnd) -> RemoteError {
        func says(_ parts: String...) -> Bool { parts.contains { end.stderr.contains($0) } }
        // Without details, which would tell how to forget the revocation.
        if says("REVOKED HOST KEY") { return .hostKeyChanged(nil) }
        if says("REMOTE HOST IDENTIFICATION HAS CHANGED") || (says("Host key for") && says("has changed")) {
            return .hostKeyChanged(ChangedHostKey(stderr: end.stderr))
        }
        if says("Host key verification failed") { return .hostKeyNotAccepted }
        if says("Permission denied (", "Too many authentication failures") { return .authenticationFailed(end.reason) }
        if says("Bad configuration option", "bad configuration options", "Bad owner or permissions", "Can't open user config file") {
            return .sshConfiguration(end.reason)
        }
        // The login shell or its startup files ended things.
        if let status = end.status, status != 255 { return .helperFailed(end.reason) }
        return .unreachable(end.reason)
    }
}
