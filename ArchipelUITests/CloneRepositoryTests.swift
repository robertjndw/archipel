import ArchipelCore
import XCTest

final class CloneRepositoryTests: ArchipelUITestCase {
    /// An island whose clones go into a folder of the sandbox, so a test never writes to the
    /// developer's own folders.
    private func workspaceCloning(into folder: URL) throws -> Workspace {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var workspace = Workspace()
        workspace.setCloneDirectory(folder, ofIsland: workspace.islands[0].id)
        return workspace
    }

    func testCloningARepositoryAddsItAsAProject() throws {
        let source = try sandbox.makeRepository(named: "origin-repo")
        let clones = sandbox.root.appending(path: "clones", directoryHint: .isDirectory)
        try launch(with: try workspaceCloning(into: clones))

        chooseMenu("File", "Clone Repository…")
        let field = app.textFields["clone.field"]
        assertExists(field, "The clone sheet did not come up.")
        field.click()
        field.typeText(source.url.path)

        let confirm = app.buttons["clone.confirm"]
        waitUntil("the sheet accepts the repository") { confirm.isEnabled }
        confirm.click()

        assertExists(sidebarProject("origin-repo"), "The clone should become a project named after its folder.")
        let cloned = clones.appending(path: "origin-repo", directoryHint: .isDirectory)
        waitUntil("the clone is on disk") {
            FileManager.default.fileExists(atPath: cloned.appending(path: ".git").path)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloned.appending(path: "README.md").path), "The clone should have the repository's files.")
    }

    func testNonsenseCannotBeCloned() throws {
        let clones = sandbox.root.appending(path: "clones", directoryHint: .isDirectory)
        try launch(with: try workspaceCloning(into: clones))

        chooseMenu("File", "Clone Repository…")
        let field = app.textFields["clone.field"]
        assertExists(field, "The clone sheet did not come up.")
        field.click()
        field.typeText("this is not a repository")

        let confirm = app.buttons["clone.confirm"]
        assertExists(confirm, "The sheet has no confirm button.")
        // Typing is done once the field says so; only then does a disabled button mean anything.
        waitUntil("the field holds the text") { (field.value as? String) == "this is not a repository" }
        XCTAssertFalse(confirm.isEnabled, "Text that names no repository should not be cloneable.")
    }
}
