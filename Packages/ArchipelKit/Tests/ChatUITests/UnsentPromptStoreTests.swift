import ArchipelCore
import Foundation
import RemoteFolderKit
import Testing
@testable import ChatUI

struct UnsentPromptStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "UnsentPromptStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var file: URL { folder.appending(path: "unsent-prompts.json") }
    private let id = Session.ID()
    private let run = UUID()

    private func inFolder(_ test: () throws -> Void) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try test()
    }

    private func typed(_ text: String) -> UnsentPromptStore.Contents { .init(prompts: [id: UnsentPrompt(text: text)]) }

    @Test func theNextRunFindsWhatWasKept() throws {
        try inFolder {
            let image = folder.appending(path: "Pasted Image.png")
            try Data([1]).write(to: image)
            let there = try #require(RemotePath(machine: UUID(), absolutePath: "/home/me/a b.swift")).url(isDirectory: false)
            let contents = UnsentPromptStore.Contents(
                prompts: [id: UnsentPrompt(text: "Half\ntyped", attachments: [image, there])], goals: [run: "Build it"]
            )
            UnsentPromptStore(fileURL: file).saveNow(contents)
            #expect(UnsentPromptStore(fileURL: file).loaded == contents)
        }
    }

    @Test func onlyTheUserCanReadIt() throws {
        try inFolder {
            let store = UnsentPromptStore(fileURL: file)
            for text in ["One", "Two"] {
                store.saveNow(typed(text))
                try #expect(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
            }
            try #expect(FileManager.default.contentsOfDirectory(atPath: folder.path) == ["unsent-prompts.json"])
        }
    }

    @Test func nothingLeftRemovesTheFile() throws {
        try inFolder {
            UnsentPromptStore(fileURL: file).saveNow(typed("Half typed"))
            UnsentPromptStore(fileURL: file).saveNow(.init())
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    /// Checking for it could hang a quit or the next start.
    @Test func aFileIsKeptWithoutLookingForIt() throws {
        try inFolder {
            let far = URL(filePath: "/Volumes/\(UUID().uuidString)/far.png")
            let contents = UnsentPromptStore.Contents(prompts: [id: UnsentPrompt(text: "", attachments: [far])])
            #expect(UnsentPromptStore(fileURL: file).saveNow(contents))
            #expect(UnsentPromptStore(fileURL: file).loaded == contents)
        }
    }

    @Test func itKnowsWhatTheNextRunWouldFind() throws {
        try inFolder {
            let store = UnsentPromptStore(fileURL: file)
            #expect(!store.holds(id))
            store.save(.init(prompts: [id: UnsentPrompt(text: "Half typed")], goals: [run: "Build it"]))
            #expect(store.holds(id) && store.holds(run) && !store.holds(UUID()))
            store.saveNow(.init(goals: [run: "Build it"]))
            #expect(!store.holds(id) && store.holds(run))
            #expect(UnsentPromptStore(fileURL: file).holds(run))
        }
    }

    @Test func onlyAChangeIsWritten() throws {
        try inFolder {
            let store = UnsentPromptStore(fileURL: file)
            store.saveNow(typed("Half typed"))
            try FileManager.default.removeItem(at: file)
            store.saveNow(typed("Half typed"))
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    /// The app is left and quit right after.
    @Test func aQuitHasTheLastWord() throws {
        try inFolder {
            let store = UnsentPromptStore(fileURL: file)
            for number in 0 ..< 50 { store.save(typed("\(number)")) }
            store.saveNow(typed("Last"))
            #expect(UnsentPromptStore(fileURL: file).loaded == typed("Last"))
        }
    }

    @Test func aDamagedFileIsReplaced() throws {
        try inFolder {
            try Data("{\"version\": 1, \"prom".utf8).write(to: file)
            let store = UnsentPromptStore(fileURL: file)
            #expect(store.loaded == .init())
            store.saveNow(typed("Half typed"))
            #expect(UnsentPromptStore(fileURL: file).loaded == typed("Half typed"))
        }
    }

    @Test func aNewerFileIsLeftAlone() throws {
        try inFolder {
            let newer = Data(#"{"version": 2, "prompts": []}"#.utf8)
            try newer.write(to: file)
            let store = UnsentPromptStore(fileURL: file)
            #expect(store.loaded == .init())
            #expect(!store.saveNow(typed("Half typed")))
            #expect(!store.saveNow(.init()))
            try #expect(Data(contentsOf: file) == newer)
        }
    }
}
