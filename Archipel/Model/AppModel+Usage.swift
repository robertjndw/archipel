import AgentKit
import ArchipelCore
import Foundation

extension AppModel {
    /// Readings that arrive with an agent's hooks are kept across launches, because the agent only
    /// sends them again once a session is running.
    func recordUsage(_ reading: ProviderUsage) {
        // The status line redraws far more often than the numbers change; skip the identical ones
        // so the bar does not re-render and the defaults are not rewritten on every keystroke.
        if let previous = usage[reading.provider], previous.windows == reading.windows,
           reading.updatedAt.timeIntervalSince(previous.updatedAt) < 60 {
            return
        }
        // Codex's logs still hold the limits of an account signed out of.
        guard UsageArchive.signOuts().accepts(reading) else { return }
        usage[reading.provider] = reading
        UsageArchive.save(usage)
    }

    /// After signing out of `agent`, whose next account has limits of its own.
    func forgetUsage(of agent: any AgentAdapter) {
        guard let provider = agent.capabilities.usage?.provider else { return }
        UsageArchive.noteSignOut(of: provider)
        usage[provider] = nil
        UsageArchive.save(usage)
    }

    /// Reads the limits of `adapter`'s subscription again, for an agent that keeps them where they
    /// can be read at any time. One without a live feed is read at launch and after each of its
    /// turns; one whose readings only arrive with its hooks has nothing to read.
    func refreshUsage(of adapter: any AgentAdapter) {
        guard let refresh = adapter.capabilities.usage?.refresh else { return }
        Task {
            let reading = await Task.detached(priority: .utility) {
                // Where the agent keeps its files is often set in a shell profile (CODEX_HOME), which
                // the sessions see and the app's own environment lacks.
                refresh.read(await LoginEnvironment.resolvedEnvironment())
            }.value
            if let reading { recordUsage(reading) }
        }
    }
}

/// The last readings in UserDefaults: a few hundred bytes, and losing them only costs a blank bar.
enum UsageArchive {
    private static let key = "usage.lastReadings"
    private static let signOutsKey = "usage.signOuts"

    static func load(defaults: UserDefaults = .standard) -> [UsageProvider: ProviderUsage] {
        guard
            let data = defaults.data(forKey: key),
            let readings = try? JSONDecoder().decode([ProviderUsage].self, from: data)
        else { return [:] }
        return Dictionary(readings.map { ($0.provider, $0) }, uniquingKeysWith: { $1 })
    }

    static func save(_ usage: [UsageProvider: ProviderUsage], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(Array(usage.values)) else { return }
        defaults.set(data, forKey: key)
    }

    static func signOuts(defaults: UserDefaults = .standard) -> UsageSignOuts {
        defaults.data(forKey: signOutsKey).flatMap { try? JSONDecoder().decode(UsageSignOuts.self, from: $0) } ?? UsageSignOuts()
    }

    static func noteSignOut(of provider: UsageProvider, defaults: UserDefaults = .standard) {
        var signOuts = signOuts(defaults: defaults)
        signOuts.signedOut(of: provider, at: .now)
        defaults.set(try? JSONEncoder().encode(signOuts), forKey: signOutsKey)
    }
}
