import Foundation
import RemoteFolderKit
import Testing
import TestSupport
@testable import InspectorUI

@MainActor
struct RemoteFolderInspectorTests {
    let decoy: RemoteDecoy

    init() throws { decoy = try RemoteDecoy() }

    @Test func aRemoteFolderIsNotListed() async {
        let model = FileTreeModel(root: decoy.remote)
        await model.refresh()
        #expect(model.nodes(in: decoy.remote)?.isEmpty != false)
        #expect(model.rootError == RemoteFolderError().localizedDescription)
    }

    @Test func aRemoteFileIsNotTrashed() throws {
        let before = try decoy.snapshot()
        let result = FileActions.trash([decoy.remote.appending(path: RemoteDecoy.fileName)])
        #expect(result.trashed.isEmpty)
        #expect(result.failures == ["\(RemoteDecoy.fileName): \(RemoteFolderError().localizedDescription)"])
        #expect(try decoy.snapshot() == before)
    }
}
