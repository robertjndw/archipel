import Foundation
import Testing
@testable import AgentKit

struct LoginShellRefreshTests {
    private let start = ContinuousClock.now
    private let profiles = ["/home/.zshrc": Date(timeIntervalSince1970: 1)]

    @Test func aChangedProfileIsReadAtOnce() {
        let refresh = LoginShellRefresh(profiles: profiles, at: start)
        #expect(refresh.isDue(found: .everything, profiles: ["/home/.zshrc": Date(timeIntervalSince1970: 2)], at: start))
        #expect(refresh.isDue(found: .some, profiles: profiles.merging(["/home/.zprofile": .now]) { $1 }, at: start))
    }

    @Test func withoutAChangeItWaitsLongerTheMoreWasFound() {
        let refresh = LoginShellRefresh(profiles: profiles, at: start)
        #expect(!refresh.isDue(found: .nothing, profiles: profiles, at: start + .seconds(5)))
        #expect(refresh.isDue(found: .nothing, profiles: profiles, at: start + .seconds(10)))
        #expect(!refresh.isDue(found: .some, profiles: profiles, at: start + .seconds(60)))
        #expect(refresh.isDue(found: .some, profiles: profiles, at: start + .seconds(600)))
        #expect(!refresh.isDue(found: .everything, profiles: profiles, at: start + .seconds(6000)))
    }

    @Test func askingStartsTheWaitAgain() {
        var refresh = LoginShellRefresh(profiles: [:], at: start)
        refresh.asked(profiles: profiles, at: start + .seconds(20))
        #expect(!refresh.isDue(found: .nothing, profiles: profiles, at: start + .seconds(25)))
    }

    @Test func findsTheProfilesThroughLinksAndCustomFolders() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "LoginShellRefresh-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let dotfiles = home.appending(path: "dotfiles", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let real = dotfiles.appending(path: "zshrc")
        try Data("export A=1".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: home.appending(path: ".zshrc"), withDestinationURL: real)

        let before = LoginShellRefresh.profiles(home: home)
        #expect(before.keys.contains { $0.hasSuffix("dotfiles/zshrc") })
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: real.path)
        #expect(LoginShellRefresh.profiles(home: home) != before)

        try Data().write(to: dotfiles.appending(path: ".zprofile"))
        #expect(LoginShellRefresh.profiles(home: home, environment: ["ZDOTDIR": dotfiles.path]).keys.contains { $0.hasSuffix("dotfiles/.zprofile") })
    }
}
