import AppKit
import ArchipelCore
import SuggestionKit

/// The condensed lines of the sessions' last messages, and the banners waiting a moment for theirs.
/// Nothing here is saved: a line is only worth anything while its message is the session's latest.
@Observable
final class AttentionLineState {
    /// Read by the sidebar rows.
    var lines = AttentionLines()
    @ObservationIgnored var generations: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var banners = BannerQueue<AppModel.WaitingBanner>()
    @ObservationIgnored var bannerTimer: Task<Void, Never>?
}

extension AppModel {
    /// How long a banner may wait for its line. The on-device model usually answers in under half
    /// of it, and the line is mostly ready by then anyway since it starts with the message.
    static let bannerLineWait = Duration.milliseconds(1500)
    /// A line that takes longer than this is given up on, so the sidebar row, which keeps its
    /// metadata while the line is written, shows the raw message after all.
    static let attentionLineTimeout = Duration.seconds(4)

    /// What `deliverNotification` was asked to post, with what has to hold still for it to go out
    /// later.
    struct WaitingBanner {
        var subject: AttentionSubject
        var activity: SessionActivity
        var title: String
        var subtitle: String
        /// The notifier's revision of the session when it was asked for.
        var revision: Int
    }

    // MARK: Writing lines

    /// Called whenever a session's `lastMessage` changes. That only happens when a turn ends or the
    /// agent asks for something (not with each message it streams), so there are no bursts to
    /// debounce, and starting here instead of at banner time usually has the line ready before a
    /// finished banner is due: those wait for the whole worktree to settle.
    func attentionMessageChanged(of id: UUID, to activity: SessionActivity) {
        let state = attentionLineState
        state.generations.removeValue(forKey: id)?.cancel()
        defer {
            // A banner waiting on the old message is no longer held up by it.
            if !state.banners.isEmpty { pumpBanners() }
        }
        // A request's text is shown exactly as the agent asked, so it gets no line.
        guard let message = activity.lastMessage, activity.pendingRequest?.summary == nil,
              let suggester = suggester(for: .notificationText)
        else {
            state.lines.forget(id)
            return
        }
        if let line = AttentionLine.withoutModel(message) {
            state.lines.set(id, source: message, line: line)
            return
        }
        let generation = state.lines.begin(id, source: message)
        state.generations[id] = Task { [weak self] in
            let line = await suggester.attentionLine(lastMessage: message)
            self?.settleAttentionLine(of: id, generation: generation, line: line)
        }
        Task { [weak self] in
            try? await Task.sleep(for: Self.attentionLineTimeout)
            self?.settleAttentionLine(of: id, generation: generation, line: nil)
        }
    }

    private func settleAttentionLine(of id: UUID, generation: Int, line: String?) {
        let state = attentionLineState
        guard state.lines.settle(id, generation: generation, line: line) else { return }
        // Only reached by the current generation, so this is its own task, or one still running
        // past the timeout.
        state.generations.removeValue(forKey: id)?.cancel()
        pumpBanners()
    }

    func forgetAttentionLine(of id: UUID) {
        let state = attentionLineState
        state.generations.removeValue(forKey: id)?.cancel()
        state.lines.forget(id)
        let wasWaiting = state.banners.contains(id)
        state.banners.remove(id)
        notifier.forgetRevision(of: id)
        // It may have been the one holding back the others.
        if wasWaiting { pumpBanners() }
    }

    func attentionLineDisplay(for id: UUID, activity: SessionActivity) -> AttentionLines.Display {
        guard settings.suggests(.notificationText) else { return .raw }
        return attentionLineState.lines.display(for: id, activity: activity)
    }

    func attentionLine(for id: UUID, activity: SessionActivity) -> String? {
        if case .line(let line) = attentionLineDisplay(for: id, activity: activity) { return line }
        return nil
    }

    // MARK: Banners that wait

    /// Queues the banner when its line is still being written, or when another banner is already
    /// waiting and this one must not overtake it. False when it can go out right away.
    func deferBanner(subject: AttentionSubject, activity: SessionActivity, title: String, subtitle: String) -> Bool {
        let state = attentionLineState
        let id = subject.id
        // Whatever the session was still waiting to say is out of date now.
        if state.banners.contains(id) {
            state.banners.remove(id)
            pumpBanners()
        }
        let banner = WaitingBanner(
            subject: subject, activity: activity, title: title, subtitle: subtitle, revision: notifier.revision(of: id)
        )
        guard waitsForLine(banner) || !state.banners.isEmpty else { return false }
        state.banners.append(banner, for: id, deadline: .now + Self.bannerLineWait)
        pumpBanners()
        return true
    }

    /// Only a body made from the last message waits. A request's summary is posted as it is.
    private func waitsForLine(_ banner: WaitingBanner) -> Bool {
        guard banner.activity.pendingRequest == nil, let message = banner.activity.lastMessage else { return false }
        return attentionLineState.lines.isPending(banner.subject.id, source: message)
    }

    /// Posts the banners at the front that are ready or out of time, in the order they were asked
    /// for, and sets a timer for the next deadline.
    private func pumpBanners() {
        let state = attentionLineState
        state.bannerTimer?.cancel()
        state.bannerTimer = nil
        let due = state.banners.takeDue(at: .now) { !waitsForLine($0) }
        for banner in due { postIfStillCurrent(banner) }
        guard let deadline = state.banners.nextDeadline else { return }
        state.bannerTimer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.pumpBanners()
        }
    }

    /// The synchronous path decided on a banner from the state at that moment. Anything that has
    /// moved since makes the banner describe something that is no longer there, or a banner the
    /// user already dealt with, so it is dropped.
    private func postIfStillCurrent(_ banner: WaitingBanner) {
        let id = banner.subject.id
        let asked = banner.activity
        // The agent may have said by now what a request is for, which makes it no other request.
        func describesTheSame(_ current: SessionActivity) -> Bool {
            guard let request = asked.pendingRequest else { return current.pendingRequest == nil && current.lastMessage == asked.lastMessage }
            return current.pendingRequest?.isSame(as: request) == true
        }
        // A post, clear or invalidation in between: a newer banner exists, the user looked at the
        // session, or its state moved on.
        guard notifier.revision(of: id) == banner.revision,
              attentionSubject(id) != nil,
              let current = activities[id], current.unread,
              current.status == asked.status,
              describesTheSame(current),
              !isBeingViewed(id)
        else { return }
        if settings.suppressesNotificationsWhileActive, NSApp.isActive { return }
        // Through the same hold as any other banner: sharing may have started while this waited.
        postBanner(subject: banner.subject, activity: current, title: banner.title, subtitle: banner.subtitle)
    }
}
