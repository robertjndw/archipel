import Darwin

/// The time the calling thread was at work in `work`, for a limit that only a blowup may reach. Unlike
/// the time on the clock it does not grow while other programs keep the Mac busy.
public func processorTime(_ work: () throws -> Void) rethrows -> Duration {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    let elapsed = try SuspendingClock().measure(work)
    // The thread's clock once gave 48 s for a run of 3 s. We don't know why, but a thread can't have
    // worked longer than the time that passed with the Mac awake.
    return min(elapsed, .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start))
}

/// Whether `work` ever takes less than `limit`, for code that must not sit out some longer delay. Waiting
/// for it takes that long every time, while a busy Mac is only slow now and then.
public func isEverQuicker(than limit: Duration, isolation: isolated (any Actor)? = #isolation, _ work: () async throws -> Duration) async rethrows -> Bool {
    for _ in 0..<5 where try await work() < limit { return true }
    return false
}
