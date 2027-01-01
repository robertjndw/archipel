import Foundation
import Testing
import TestSupport
@testable import ArchipelCore

final class InstanceLockTests {
    // Short, since socket paths are limited to about 100 bytes.
    let folder = URL.temporaryDirectory.appending(path: "lock-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    var socket: URL { folder.appending(path: "hook.sock") }

    deinit { try? FileManager.default.removeItem(at: folder) }

    @Test func aSecondCopyIsToldWhoHasTheFolder() throws {
        let first = try InstanceLock(folder: folder, socket: socket)
        #expect(throws: InstanceLock.Failure.held(by: getpid())) { try InstanceLock(folder: folder, socket: socket) }
        withExtendedLifetime(first) {}
    }

    @Test func anotherFolderIsFree() throws {
        let first = try InstanceLock(folder: folder.appending(path: "a"), socket: socket)
        let second = try InstanceLock(folder: folder.appending(path: "b"), socket: socket)
        withExtendedLifetime((first, second)) {}
    }

    @Test func aFileLeftByACrashIsNoLock() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("99999999\n".utf8).write(to: folder.appending(path: InstanceLock.fileName))
        let lock = try InstanceLock(folder: folder, socket: socket)
        #expect(throws: InstanceLock.Failure.held(by: getpid())) { try InstanceLock(folder: folder, socket: socket) }
        withExtendedLifetime(lock) {}
    }

    /// Spawned with nothing closed for it, unlike `Process`, which closes every descriptor itself.
    @Test func aChildThatOutlivesTheAppDoesNotKeepTheLock() throws {
        var lock: InstanceLock? = try InstanceLock(folder: folder, socket: socket)
        var child: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("60"), nil]
        defer { arguments.forEach { free($0) } }
        try #require(posix_spawn(&child, "/bin/sleep", nil, nil, &arguments, nil) == 0)
        defer {
            kill(child, SIGKILL)
            // It was killed, so this returns at once.
            waitpid(child, nil, 0)
        }
        withExtendedLifetime(lock) {}
        lock = nil
        // Other tests start processes too, and between fork and exec one of those has the descriptor.
        _ = try InstanceLock(folder: folder, socket: socket, patience: .seconds(5))
    }

    @Test func aCopyOnItsWayOutIsWaitedFor() async throws {
        let first = Locked<InstanceLock?>(try InstanceLock(folder: folder, socket: socket))
        let (folder, socket) = (folder, socket)
        async let second = blocking { try InstanceLock(folder: folder, socket: socket, patience: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(150))
        first.withLock { $0 = nil }
        _ = try await second
    }

    /// The lock file's path is a folder here, which can't be opened for writing.
    @Test func aCopyIsFoundByItsSocketWhenTheFileCannotBeLocked() throws {
        try FileManager.default.createDirectory(at: folder.appending(path: InstanceLock.fileName), withIntermediateDirectories: true)
        // Not `held`, so with no other copy there the app still starts.
        #expect { try InstanceLock(folder: folder, socket: socket) } throws: { if case .system? = $0 as? InstanceLock.Failure { true } else { false } }
        let connections = Locked<[Int32]>([])
        defer { connections.withLock { $0.forEach { close($0) } } }
        let other = try UnixSocketListener(path: socket.path, queue: DispatchQueue(label: "instance-lock-test")) { fd in connections.withLock { $0.append(fd) } }
        #expect(throws: InstanceLock.Failure.held(by: getpid())) { try InstanceLock(folder: folder, socket: socket) }
        other.stop()
        #expect { try InstanceLock(folder: folder, socket: socket) } throws: { if case .system? = $0 as? InstanceLock.Failure { true } else { false } }
    }

    /// The app crashed, and a program it had started still has its socket.
    @Test func aSocketWhoseOwnerIsGoneIsNoCopy() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Perl stands in for the app: it listens, starts a child with the socket and ends.
        let script = """
        use Socket; socket(my $s, AF_UNIX, SOCK_STREAM, 0); bind($s, sockaddr_un($ARGV[0])); listen($s, 5);
        my $child = fork(); if (!$child) { close(STDOUT); close(STDERR); sleep(60); exit } print $child;
        """
        let child = try await #require(pid_t(runProcess(URL(filePath: "/usr/bin/perl"), ["-e", script, socket.path]).text))
        defer { kill(child, SIGKILL) }
        #expect(UnixSocketListener.listeningProcess(path: socket.path) == nil)
        _ = try InstanceLock(folder: folder, socket: socket)
    }

    @Test func aCopyFromBeforeTheLockIsFoundByItsSocket() throws {
        let queue = DispatchQueue(label: "instance-lock-test")
        // Open until the end, as the app keeps it: the peer of a closed connection has no process id.
        let connections = Locked<[Int32]>([])
        defer { connections.withLock { $0.forEach { close($0) } } }
        let old = try UnixSocketListener(path: socket.path, queue: queue) { fd in connections.withLock { $0.append(fd) } }
        #expect(throws: InstanceLock.Failure.held(by: getpid())) { try InstanceLock(folder: folder, socket: socket) }
        old.stop()
        _ = try InstanceLock(folder: folder, socket: socket, patience: .seconds(5))
    }
}
