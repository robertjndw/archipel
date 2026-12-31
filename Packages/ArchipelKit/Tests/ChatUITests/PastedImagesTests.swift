import Foundation
import Testing
@testable import ChatUI

struct PastedImagesTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "PastedImagesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var images: PastedImages { PastedImages(folder: folder) }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int
    }

    private func age(_ url: URL, days: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86400)], ofItemAtPath: url.path(percentEncoded: false))
    }

    @Test func onlyTheUserCanReadThem() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try #require(images.add(Data([1, 2])))
        #expect(try Data(contentsOf: image) == Data([1, 2]))
        #expect(try permissions(image) == 0o600 && permissions(folder) == 0o700)
        #expect(image.pathExtension == "png")
        #expect(try #require(images.add(Data([1, 2]))) != image)
    }

    @Test func anOldOneGoesOnceNothingNamesIt() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (kept, old, new) = try (#require(images.add(Data([1]))), #require(images.add(Data([2]))), #require(images.add(Data([3]))))
        for image in [kept, old] { try age(image, days: 4) }
        images.removeOld(keeping: [kept, URL(filePath: "/repo/a.swift")])
        #expect(FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: old.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: new.path(percentEncoded: false)))
        images.removeOld(keeping: [])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [new.lastPathComponent])
    }

    @Test func nothingElseIsRemoved() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try #require(images.add(Data([1])))
        let other = folder.deletingLastPathComponent().appending(path: "other-\(UUID().uuidString).png")
        try Data().write(to: other)
        defer { try? FileManager.default.removeItem(at: other) }
        images.remove(other)
        images.remove(image)
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        // A missing folder is fine.
        PastedImages(folder: folder.appending(path: "none")).removeOld(keeping: [])
    }

    @MainActor @Test func aPastedImageIsAttachedAndCountsAsNeeded() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var configuration = ChatSession.Configuration(
            agentName: "Agent", workingDirectory: "/repo", clientInfo: .init(name: "test", version: "1"), resolveLaunch: { _ in throw CancellationError() }
        )
        configuration.pastedImages = images
        let chat = ChatSession(configuration: configuration)
        chat.attachPastedImage(Data([1]))
        let image = try #require(chat.attachments.first)
        #expect(image.deletingLastPathComponent().lastPathComponent == folder.lastPathComponent)
        #expect(chat.filesOfUnsentPrompts == [image])

        // A file in the folder's place, so saving fails.
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        chat.attachPastedImage(Data([1]))
        #expect(chat.attachments == [image] && chat.notice != nil)
    }

    @Test func theChatsWithAJournalAreFound() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let chat = UUID()
        for name in ["\(chat.uuidString.lowercased()).journal", "\(UUID().uuidString.lowercased()).journal.new", "notes.txt"] {
            try Data().write(to: folder.appending(path: name))
        }
        #expect(RemoteChatAgent.chatsWithJournals(in: folder) == [chat])
        #expect(RemoteChatAgent.chatsWithJournals(in: folder.appending(path: "none")).isEmpty)
    }
}
