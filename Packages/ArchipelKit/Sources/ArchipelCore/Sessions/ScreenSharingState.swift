import Observation

/// Whether other people can probably see this screen. Everything that hides a session's text uses this
/// one answer, or one place could show text that another has just hidden.
///
/// Reading it means going through every process on the Mac, so that happens off the main thread.
/// `isShared` is the last answer. Call `refresh()` before showing text, since sharing may have started
/// meanwhile.
@MainActor @Observable
public final class ScreenSharingState {
    /// True until the first answer, so that text stays hidden until then.
    public private(set) var isShared = true
    @ObservationIgnored private var reading: Task<Bool, Never>?
    @ObservationIgnored private let read: @Sendable () -> Bool?

    /// `read` returns nil when it couldn't tell, which counts as shared.
    public init(read: @escaping @Sendable () -> Bool?) {
        self.read = read
    }

    /// Reads it again and returns the new answer. Calls that come while a read is under way share it.
    @discardableResult
    public func refresh() async -> Bool {
        let current: Task<Bool, Never>
        if let reading {
            current = reading
        } else {
            let read = read
            current = Task.detached(priority: .utility) { read() ?? true }
            reading = current
        }
        let answer = await current.value
        // By the time a second caller gets here, a newer read may have answered already.
        if reading == current {
            reading = nil
            if isShared != answer { isShared = answer }
        }
        return isShared
    }
}
