import ArchipelCore
import SwiftUI

struct RenameTarget: Identifiable {
    enum Kind {
        case project(Project.ID)
        case session(Session.ID)
        case run(UUID)
    }

    let id = UUID()
    var kind: Kind
    var name: String

    var title: String {
        switch kind {
        case .project: String(localized: "Rename Project")
        case .session: String(localized: "Rename Session")
        case .run: String(localized: "Rename Run")
        }
    }
}

extension View {
    func renameAlert(_ target: Binding<RenameTarget?>) -> some View {
        modifier(RenameAlert(target: target))
    }
}

private struct RenameAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var target: RenameTarget?

    func body(content: Content) -> some View {
        content.alert(target?.title ?? String(localized: "Rename"), item: $target) { target in
            RenameFields(target: target) { name in
                switch target.kind {
                case .project(let id): model.renameProject(id, to: name)
                case .session(let id): model.renameSession(id, to: name)
                case .run(let id): model.orchestrator.engine(for: id)?.rename(name)
                }
            }
        }
    }
}

private struct RenameFields: View {
    let target: RenameTarget
    let commit: (String) -> Void
    @State private var name = ""

    var body: some View {
        TextField("Name", text: $name)
            .onAppear { name = target.name }
        Button("Rename") {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { commit(trimmed) }
        }
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Button("Cancel", role: .cancel) {}
    }
}

#if DEBUG
#Preview("Project") {
    @Previewable @State var target: RenameTarget? = RenameTarget(kind: .project(PreviewFixtures.appProjectID), name: "Orbit")
    Color.clear
        .frame(width: 400, height: 300)
        .renameAlert($target)
        .environment(AppModel.preview())
}

#Preview("Session") {
    @Previewable @State var target: RenameTarget? = RenameTarget(kind: .session(PreviewFixtures.reviewSessionID), name: "Review")
    Color.clear
        .frame(width: 400, height: 300)
        .renameAlert($target)
        .environment(AppModel.preview())
}
#endif
