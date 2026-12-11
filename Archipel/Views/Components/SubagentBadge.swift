import SwiftUI
import UISupport

/// "+3" next to a session's status while its agent has subagents running. Styled after the count
/// badges in Mail's sidebar.
struct SubagentBadge: View {
    let count: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if count > 0 {
            Text(verbatim: "+\(count)")
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(count)))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(.quaternary, in: .capsule)
                .fixedSize()
                .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                .help(Self.description(count))
                .accessibilityLabel(Self.description(count))
        }
    }

    static func description(_ count: Int) -> String {
        count == 1 ? String(localized: "1 subagent running") : String(localized: "\(count) subagents running")
    }
}

#if DEBUG
#Preview {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
        ForEach([0, 1, 3, 12, 128], id: \.self) { count in
            GridRow {
                Text(count == 0 ? "0 (hidden)" : "\(count)").foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    SubagentBadge(count: count)
                    OrbitIndicator().controlSize(.mini)
                }
            }
        }
    }
    .padding()
}
#endif
