import AgentKit
import ArchipelCore
import SwiftUI
import UISupport

/// The focused session's model, how full its context window is, and how long its prompt cache stays
/// warm. Only Claude's terminal sessions and chats report the window and the cache, and only after
/// the first reply. Other tabs show nothing there, since a guess would look like a measurement.
struct ContextItem: View {
    /// The model and the context are two toggles for one item, so the label draws what is on.
    var showsModel = true
    var showsContext = true
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @State private var showsDetails = false

    var body: some View {
        let settings = model.settings
        if let id = window.focusedSessionID {
            let modelName = showsModel ? model.modelName(for: id) : nil
            let context = showsContext ? model.context(of: id) : nil
            // While Claude works every request refreshes the cache anyway, so a countdown is noise.
            let cache = model.activity(for: id).isBusy ? nil : model.promptCache(of: id)
            if modelName != nil || context != nil {
                Button {
                    showsDetails.toggle()
                } label: {
                    ContextLabel(
                        modelName: modelName, usedPercent: context?.usedPercent, cache: context == nil ? nil : cache,
                        display: settings.usageDisplay, fill: settings.usageBarFill
                    )
                    .frame(maxHeight: .infinity)
                    .contentShape(.rect)
                    // Another session's label is a new one that shows its values at once. As the same
                    // label it would sweep there, as if the context had just filled. Not on the button,
                    // or a switch would close the popover.
                    .id(id)
                    .transition(.identity)
                }
                .buttonStyle(.plain)
                .help(ContextLabel.parts(modelName: modelName, usedPercent: context?.usedPercent).detailsHelp)
                .accessibilityIdentifier("statusBar.context")
                .popover(isPresented: $showsDetails, arrowEdge: .top) {
                    ContextDetails(sessionID: id)
                }
            }
        }
    }
}

/// The ring and the cache countdown from values only, so the Settings preview can draw it too.
struct ContextLabel: View {
    /// Leads the label, since it changes least. Nil when the model is off or still unknown.
    var modelName: String?
    /// Nil before the first reply, or when only the model is on: no ring then.
    let usedPercent: Double?
    /// Nil when the cache is unknown or not worth a countdown right now.
    let cache: PromptCacheState?
    let display: AppSettings.UsageDisplay
    let fill: AppSettings.UsageBarFill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let percent = usedPercent.map { Int($0.rounded()) }
        TimelineView(CacheCountdown.schedule(for: cache, from: .now)) { timeline in
            let countdown = cache.map { CacheCountdown(cache: $0, now: timeline.date) }
            HStack(spacing: 10) {
                if let modelName {
                    // The size of the window is in the popover, the bar only needs to tell models apart.
                    Text(Self.barName(modelName))
                        .foregroundStyle(.secondary)
                }
                if let usedPercent, let percent {
                    HStack(spacing: 4) {
                        // Percentages show the number used, so the ring follows it. Only bars have a fill setting.
                        ContextRing(usedPercent: usedPercent, fill: display == .bars ? fill : .used)
                        // Next to the model a second number crowds the bar. The ring still turns
                        // orange and red, and the popover has the exact figure.
                        if display == .numbers, modelName == nil {
                            Text("\(percent)%")
                                .foregroundStyle(UsageColor.style(for: usedPercent, calm: .secondary))
                                .contentTransition(.numericText(value: Double(percent)))
                                .animation(reduceMotion ? nil : Motion.change, value: percent)
                        }
                    }
                }
                if let countdown {
                    if countdown.isWarm {
                        HStack(spacing: 3) {
                            Image(systemName: "timer")
                            Text(countdown.shortText)
                                .contentTransition(.numericText(countsDown: true))
                                .animation(reduceMotion ? nil : Motion.disclosure, value: countdown.shortText)
                        }
                        .foregroundStyle(countdown.isRunningOut ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .motionTransition(AnyTransition(.blurReplace), reduced: .fadeIn)
                    } else {
                        Text("Cache expired")
                            .foregroundStyle(.secondary)
                            .motionTransition(AnyTransition(.blurReplace), reduced: .fadeIn)
                    }
                }
            }
            // The countdown leaves with every prompt and is back when the turn ends.
            .motion(Motion.disclosure, value: countdown?.isWarm)
            .lineLimit(1)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.parts(modelName: modelName, usedPercent: usedPercent).accessibilityLabel)
            .accessibilityValue([modelName, percent.map { String(localized: "\($0) percent") }, countdown?.spokenText].compactMap(\.self).joined(separator: ", "))
        }
    }

    /// Which halves are on, so the tooltip and VoiceOver don't mention one that isn't drawn.
    enum Parts {
        case model, context, both

        var accessibilityLabel: String {
            switch self {
            case .model: String(localized: "Model")
            case .context: String(localized: "Context")
            case .both: String(localized: "Model and context")
            }
        }

        var detailsHelp: String {
            switch self {
            case .model: String(localized: "Show Model Details")
            case .context: String(localized: "Show Context Details")
            case .both: String(localized: "Show Model and Context Details")
            }
        }
    }

    static func parts(modelName: String?, usedPercent: Double?) -> Parts {
        switch (modelName != nil, usedPercent != nil) {
        case (true, false): .model
        case (true, true): .both
        default: .context
        }
    }

    /// "Sonnet 4.6 (1M context)" becomes "Sonnet 4.6".
    static func barName(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "("), open > name.startIndex else { return name }
        let base = name[..<open].trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? name : base
    }
}

/// A ring as tall as the SF Symbols beside it, filled the way the usage bars are. Neutral
/// until it is worth watching: the tint is kept for what wants attention.
struct ContextRing: View {
    let usedPercent: Double
    let fill: AppSettings.UsageBarFill
    var diameter: CGFloat = 11
    var lineWidth: CGFloat = 1.5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let used = min(max(usedPercent, 0), 100)
        let filled = fill == .used ? used : 100 - used
        ZStack {
            Circle()
                .strokeBorder(.quaternary, lineWidth: lineWidth)
            // A round cap would draw a dot at 0%, which reads as something being there.
            if filled > 0 {
                Circle()
                    .inset(by: lineWidth / 2)
                    .trim(from: 0, to: filled / 100)
                    .stroke(UsageColor.style(for: used, calm: .secondary), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: diameter, height: diameter)
        .animation(reduceMotion ? nil : Motion.change, value: filled)
    }
}

/// What is left of a warm cache, in the words the status bar and VoiceOver use.
struct CacheCountdown {
    let cache: PromptCacheState
    let now: Date

    var isWarm: Bool { cache.isWarm(at: now) }
    private var remaining: TimeInterval { cache.expiresAt.timeIntervalSince(now) }

    /// The last five minutes of an hour, or the last one of five: late enough that it only shows
    /// when a reply soon still saves the rebuild.
    var isRunningOut: Bool {
        isWarm && remaining <= (cache.ttl >= 3600 ? 5 * 60 : 60)
    }

    var shortText: String {
        remaining > 60 ? String(localized: "\(Int((remaining / 60).rounded(.up))) min") : String(localized: "\(Int(remaining.rounded(.up))) sec")
    }

    var spokenText: String {
        guard isWarm else { return String(localized: "cache expired") }
        let left = remaining > 60
            ? Duration.seconds(60 * (remaining / 60).rounded(.up)).formatted(.units(allowed: [.minutes], width: .wide))
            : Duration.seconds(remaining.rounded(.up)).formatted(.units(allowed: [.seconds], width: .wide))
        return String(localized: "cache expires in \(left)")
    }

    /// The moments the text changes: every minute counting back from the expiry, every second in
    /// the last one, and the expiry itself. Empty once it has passed, so an expired cache stops ticking.
    static func schedule(for cache: PromptCacheState?, from now: Date) -> ExplicitTimelineSchedule<[Date]> {
        guard let cache, cache.isWarm(at: now) else { return .explicit([]) }
        let expiry = cache.expiresAt
        let left = expiry.timeIntervalSince(now)
        let minutes = (1...max(1, Int(left / 60))).map { expiry.addingTimeInterval(-60 * Double($0)) }
        let seconds = (0..<60).map { expiry.addingTimeInterval(-Double($0)) }
        return .explicit((minutes + seconds).filter { $0 > now }.sorted())
    }
}

enum ContextFormat {
    /// "122k", "1M": the precision of a status line, not of a bill.
    static func tokens(_ count: Int) -> String {
        let thousands = Int((Double(count) / 1000).rounded())
        // Anything from 999,500 up would otherwise show as "1000k".
        if thousands >= 1000 {
            return (Double(count) / 1_000_000).formatted(.number.precision(.fractionLength(0...1))) + "M"
        }
        if count >= 1000 { return "\(thousands)k" }
        return "\(count)"
    }

    /// For the tab's tooltip. The cache as a time rather than a countdown, since a tooltip does not tick.
    static func summary(of context: SessionContext, cache: PromptCacheState?, at now: Date) -> String {
        let percent = String(localized: "Context \(Int(context.usedPercent.rounded()))% full")
        guard let cache else { return percent }
        let time = cache.expiresAt.formatted(date: .omitted, time: .shortened)
        return percent + (cache.isWarm(at: now) ? String(localized: ", cache warm until \(time)") : String(localized: ", cache expired at \(time)"))
    }
}

/// What a click on the context shows: the session, its tokens, and its cache in plain words.
struct ContextDetails: View {
    @Environment(AppModel.self) private var model
    let sessionID: Session.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Read live, so the popover keeps up with a turn that ends while it is open.
        let context = model.context(of: sessionID)
        let modelName = model.modelName(for: sessionID)
        if context != nil || modelName != nil {
            let cache = model.promptCache(of: sessionID)
            let isWorking = model.activity(for: sessionID).isBusy
            TimelineView(.explicit(cache.map { [$0.expiresAt] } ?? [])) { timeline in
                VStack(alignment: .leading, spacing: 14) {
                    header(modelName: modelName)
                    if let context {
                        contextWindow(context)
                    } else if canReportContext {
                        Text("Context shows up after the first reply.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let cache {
                        cacheDetails(cache, isWorking: isWorking, now: timeline.date)
                    }
                    if context != nil {
                        Text("Compacting or switching models clears the cache, and Anthropic may drop it sooner.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
                .frame(width: 320)
            }
        }
    }

    /// Most terminal agents never report a context window, so don't promise one.
    private var canReportContext: Bool {
        guard let session = model.workspace.session(id: sessionID) else { return false }
        return session.effectiveInterface == .acp || model.effectiveAgent(for: session).adapter.capabilities.reportsContextInTerminal
    }

    private func header(modelName: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if let session = model.workspace.session(id: sessionID) {
                let agent = model.effectiveAgent(for: session).adapter
                Label(session.displayTitle, symbol: agent.symbolName)
                    .font(.headline)
                    .lineLimit(1)
            }
            Spacer()
            if let modelName {
                Text(modelName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func contextWindow(_ context: SessionContext) -> some View {
        // Only bars have a fill setting, see ContextLabel.
        let fill = model.settings.usageDisplay == .bars ? model.settings.usageBarFill : .used
        let percent = Int(context.usedPercent.rounded())
        // What the text says, so its digits roll the way that number moves.
        let shown = fill == .used ? percent : 100 - percent
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context window")
                Spacer()
                Text(fill == .used ? "\(shown)% used" : "\(shown)% left")
                    .monospacedDigit()
                    .foregroundStyle(UsageColor.style(for: context.usedPercent, calm: .primary))
                    .contentTransition(.numericText(value: Double(shown)))
                    .animation(reduceMotion ? nil : Motion.change, value: shown)
            }
            .font(.callout)
            UsageBar(usedPercent: context.usedPercent, fill: fill, height: 6, calm: AnyShapeStyle(.secondary))
            Text("\(ContextFormat.tokens(context.usedTokens)) of \(ContextFormat.tokens(context.windowSize)) tokens")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func cacheDetails(_ cache: PromptCacheState, isWorking: Bool, now: Date) -> some View {
        let time = cache.expiresAt.formatted(date: .omitted, time: .shortened)
        let isWarm = isWorking || cache.isWarm(at: now)
        let ttl = Duration.seconds(cache.ttl).formatted(.units(allowed: [.hours, .minutes], width: .wide))
        let (status, explanation) = if isWorking {
            (String(localized: "Warm"), String(localized: "Every request keeps it warm while Claude works."))
        } else if isWarm {
            (String(localized: "Warm until \(time)"), String(localized: "Kept for \(ttl) after each request."))
        } else {
            (String(localized: "Expired at \(time)"), String(localized: "The next message rebuilds it."))
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("Prompt cache")
                Spacer()
                Text(status)
                    .foregroundStyle(isWarm ? .primary : .secondary)
            }
            .font(.callout)
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

#if DEBUG
#Preview("Context Labels") {
    let warm = PromptCacheState(lastRequestAt: .now.addingTimeInterval(-12 * 60), ttl: 3600)
    let late = PromptCacheState(lastRequestAt: .now.addingTimeInterval(-57 * 60), ttl: 3600)
    let lastSeconds = PromptCacheState(lastRequestAt: .now.addingTimeInterval(-270), ttl: 300)
    let expired = PromptCacheState(lastRequestAt: .now.addingTimeInterval(-2 * 3600), ttl: 3600)
    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
        GridRow {
            Text("Numbers").foregroundStyle(.secondary)
            ContextLabel(usedPercent: 12, cache: warm, display: .numbers, fill: .used)
            ContextLabel(usedPercent: 78, cache: late, display: .numbers, fill: .used)
            ContextLabel(usedPercent: 94, cache: expired, display: .numbers, fill: .used)
        }
        GridRow {
            Text("Ring, used").foregroundStyle(.secondary)
            ContextLabel(usedPercent: 12, cache: lastSeconds, display: .bars, fill: .used)
            ContextLabel(usedPercent: 78, cache: nil, display: .bars, fill: .used)
            ContextLabel(usedPercent: 94, cache: expired, display: .bars, fill: .used)
        }
        GridRow {
            Text("Ring, left").foregroundStyle(.secondary)
            ContextLabel(usedPercent: 12, cache: warm, display: .bars, fill: .remaining)
            ContextLabel(usedPercent: 78, cache: nil, display: .bars, fill: .remaining)
            ContextLabel(usedPercent: 94, cache: expired, display: .bars, fill: .remaining)
        }
    }
    .font(StatusBarMetrics.font)
    .monospacedDigit()
    .padding()
}

#Preview("Context Labels with model") {
    let warm = PromptCacheState(lastRequestAt: .now.addingTimeInterval(-12 * 60), ttl: 3600)
    VStack(alignment: .leading, spacing: 12) {
        ContextLabel(modelName: "Opus 4.7", usedPercent: 12, cache: warm, display: .numbers, fill: .used)
        ContextLabel(modelName: "Sonnet 4.6 (1M context)", usedPercent: 78, cache: nil, display: .bars, fill: .used)
        ContextLabel(modelName: "Opus", usedPercent: nil, cache: nil, display: .bars, fill: .used)
    }
    .font(StatusBarMetrics.font)
    .monospacedDigit()
    .padding()
}

#Preview("Context Details") {
    let model = AppModel.preview()
    HStack(alignment: .top, spacing: 24) {
        ContextDetails(sessionID: PreviewFixtures.reviewSessionID)
        ContextDetails(sessionID: PreviewFixtures.claudeSessionID)
        ContextDetails(sessionID: PreviewFixtures.idleSessionID)
    }
    .environment(model)
    .padding()
}
#endif
