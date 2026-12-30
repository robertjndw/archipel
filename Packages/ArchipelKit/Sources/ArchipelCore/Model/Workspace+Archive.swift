import Foundation

// Archived things are not live: they stay out of `allWorktrees`, `allSessionIDs` and
// `allOrchestratorRunIDs`, so the app closes their sessions like any removed worktree's. Whatever
// must still treat them as existing (review comments, orchestrator run files, taken paths) reads
// `allArchivedWorktrees` instead.

extension Workspace {
    // MARK: Lookups

    /// Looks in live islands only, like the mutating worktree functions below.
    public func archivedWorktree(id: Worktree.ID) -> ArchivedWorktree? {
        project(containingArchivedWorktree: id)?.archivedWorktrees.first { $0.id == id }
    }

    public func project(containingArchivedWorktree id: Worktree.ID) -> Project? {
        islands.lazy.flatMap(\.projects).first { $0.archivedWorktrees.contains { $0.id == id } }
    }

    public var hasArchive: Bool {
        !archivedIslands.isEmpty || islands.contains { $0.projects.contains { !$0.archivedWorktrees.isEmpty } }
    }

    /// Archived islands included. For what has to outlast the time a project spends in one.
    public var projectsOfAllIslands: [Project] {
        (islands + archivedIslands.map(\.island)).flatMap(\.projects)
    }

    /// Every worktree that is not live but must still count as existing: archived worktrees of live
    /// projects, the live worktrees of archived islands, and the archived worktrees of their projects.
    public var allArchivedWorktrees: [Worktree] {
        let ofLiveProjects = islands.flatMap { $0.projects.flatMap { $0.archivedWorktrees.map(\.worktree) } }
        let ofArchivedIslands = archivedIslands.flatMap { archived in
            archived.island.projects.flatMap { $0.worktrees + $0.archivedWorktrees.map(\.worktree) }
        }
        return ofLiveProjects + ofArchivedIslands
    }

    /// Their run files must be kept, or restoring would bring back a tab for a run that is gone.
    public var archivedOrchestratorRunIDs: Set<UUID> {
        Set(allArchivedWorktrees.lazy.flatMap(\.orchestratorRunIDs))
    }

    // MARK: Worktrees

    /// Nil, changing nothing, for the main checkout or an unknown worktree. Selection moves to the
    /// main checkout exactly as when the worktree is removed.
    @discardableResult
    public mutating func archiveWorktree(id: Worktree.ID, at date: Date = Date(), mergedHead: String? = nil) -> ArchivedWorktree? {
        guard let removed = removal(ofWorktree: id), !removed.worktree.isMain else { return nil }
        var index = removed.index
        for other in (project(id: removed.projectID)?.archivedWorktrees ?? []).map(\.index).sorted() where other <= index { index += 1 }
        let entry = ArchivedWorktree(worktree: removed.worktree, index: index, archivedAt: date, mergedHead: mergedHead)
        removeWorktree(id: id)
        updateProject(id: removed.projectID) { $0.archivedWorktrees.append(entry) }
        return entry
    }

    public mutating func updateArchivedWorktree(id: Worktree.ID, _ change: (inout ArchivedWorktree) -> Void) {
        guard let projectID = project(containingArchivedWorktree: id)?.id else { return }
        updateProject(id: projectID) { project in
            guard let i = project.archivedWorktrees.firstIndex(where: { $0.id == id }) else { return }
            change(&project.archivedWorktrees[i])
        }
    }

    /// Puts the worktree back in its place and selects it unless `select` is false. False, changing
    /// nothing, when the entry is unknown or the worktree cannot return: a live one has its id or one
    /// of its sessions, or the project already lists something at its path.
    @discardableResult
    public mutating func restoreArchivedWorktree(id: Worktree.ID, select: Bool = true) -> Bool {
        guard let project = project(containingArchivedWorktree: id),
              let entry = project.archivedWorktrees.first(where: { $0.id == id }),
              worktree(id: id) == nil,
              restore(RemovedWorktree(
                  worktree: entry.worktree, projectID: project.id,
                  index: entry.index - project.archivedWorktrees.count { $0.id != id && $0.index < entry.index }
              ), select: select)
        else { return false }
        updateProject(id: project.id) { $0.archivedWorktrees.removeAll { $0.id == id } }
        return true
    }

    /// Forgets the entry. Cleaning up the repository is up to the caller.
    @discardableResult
    public mutating func deleteArchivedWorktree(id: Worktree.ID) -> ArchivedWorktree? {
        guard let entry = archivedWorktree(id: id), let projectID = project(containingArchivedWorktree: id)?.id else { return nil }
        updateProject(id: projectID) { project in
            project.archivedWorktrees.removeAll { $0.id == id }
            for i in project.archivedWorktrees.indices where project.archivedWorktrees[i].index > entry.index {
                project.archivedWorktrees[i].index -= 1
            }
        }
        return entry
    }

    // MARK: Islands

    /// Nil for an unknown island or the last one, which the workspace cannot do without.
    @discardableResult
    public mutating func archiveIsland(id: Island.ID, at date: Date = Date()) -> ArchivedIsland? {
        guard let index = islands.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = ArchivedIsland(
            island: islands[index], index: index, selectedWorktreeID: selectedWorktreeIDByIsland[id], archivedAt: date
        )
        guard removeIsland(id: id) else { return nil }
        archivedIslands.append(entry)
        return entry
    }

    /// Puts the island back, clamped to the switcher as it is now, and selects it with the
    /// worktree it remembered. A session whose conversation is open in another tab by now stays away.
    /// False, changing nothing, when the entry is unknown or something in it is live again (its id,
    /// or the id of a project, worktree or session).
    @discardableResult
    public mutating func restoreArchivedIsland(id: Island.ID) -> Bool {
        guard let entry = archivedIslands.first(where: { $0.id == id }), restore(entry) else { return false }
        archivedIslands.removeAll { $0.id == id }
        return true
    }

    private mutating func restore(_ entry: ArchivedIsland) -> Bool {
        var entry = entry
        let id = entry.id
        let projects = entry.island.projects
        let worktrees = projects.flatMap(\.worktrees)
        guard island(id: id) == nil,
              projects.allSatisfy({ project(id: $0.id) == nil }),
              worktrees.allSatisfy({ worktree(id: $0.id) == nil }),
              allSessionIDs.isDisjoint(with: worktrees.flatMap(\.sessions).map(\.id))
        else { return false }
        for p in projects.indices {
            entry.island.projects[p].worktrees = projects[p].worktrees.map(withoutHeldConversations)
        }
        islands.insert(entry.island, at: min(max(entry.index, 0), islands.count))
        selectedIslandID = id
        if let remembered = entry.selectedWorktreeID, worktrees.contains(where: { $0.id == remembered }) {
            selectedWorktreeIDByIsland[id] = remembered
        }
        return true
    }

    /// The snapshot to keep before deleting the island, the same an archived one leaves.
    public func removal(ofIsland id: Island.ID, at date: Date = Date()) -> ArchivedIsland? {
        guard let index = islands.firstIndex(where: { $0.id == id }) else { return nil }
        return ArchivedIsland(island: islands[index], index: index, selectedWorktreeID: selectedWorktreeIDByIsland[id], archivedAt: date)
    }

    /// Brings back an island that was deleted, as `restoreArchivedIsland` does an archived one. Its
    /// folders were free to be added again since, in which case it is refused.
    @discardableResult
    public mutating func restoreRemovedIsland(_ removed: ArchivedIsland) -> Bool {
        !holdsAny(of: removed.island.projects) && restore(removed)
    }

    @discardableResult
    public mutating func deleteArchivedIsland(id: Island.ID) -> ArchivedIsland? {
        guard let i = archivedIslands.firstIndex(where: { $0.id == id }) else { return nil }
        return archivedIslands.remove(at: i)
    }
}
