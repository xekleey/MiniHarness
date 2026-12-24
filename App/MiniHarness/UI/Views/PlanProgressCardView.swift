import MiniAgentCore
import SwiftUI

/// Floating live `PlanStore` progress surface pinned transparently above the chat transcript.
///
/// - Collapsed: compact centered content-hugging Liquid Glass capsule (`Capsule`) that lets
///   scrolling transcript content refract beneath it with minimal vertical footprint.
/// - Expanded: morphs cleanly via shared `glassEffectID` into a continuous rounded Liquid Glass
///   panel (`cornerRadius = 22`) with bounded-height scrollable steps for long plans.
struct PlanProgressCardView: View {
    let plan: SessionPlan
    var onExpandedChanged: ((Bool) -> Void)? = nil
    @State private var isExpanded: Bool
    @Namespace private var glassNamespace

    init(
        plan: SessionPlan,
        initiallyExpanded: Bool = false,
        onExpandedChanged: ((Bool) -> Void)? = nil
    ) {
        self.plan = plan
        self.onExpandedChanged = onExpandedChanged
        self._isExpanded = State(initialValue: initiallyExpanded)
    }

    private var totalCount: Int {
        plan.steps.count
    }

    private var completedCount: Int {
        plan.steps.filter { $0.status == .completed || $0.status == .skipped }.count
    }

    private var isAllCompleted: Bool {
        totalCount > 0 && completedCount >= totalCount
    }

    private var hasBlockedStep: Bool {
        plan.steps.contains { $0.status == .blocked }
    }

    private var progressFraction: Double {
        guard totalCount > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completedCount) / Double(totalCount)))
    }

    private var accentColor: Color {
        if hasBlockedStep { return .red }
        return isAllCompleted ? .green : .accentColor
    }

    private var activeStep: PlanStep? {
        plan.steps.first { $0.status == .inProgress }
            ?? plan.steps.first { $0.status == .blocked }
            ?? plan.steps.first { $0.status == .pending }
    }

    private var collapsedHeadline: String {
        if isAllCompleted {
            return plan.goal
        }
        return activeStep?.title ?? plan.goal
    }

    var body: some View {
        LiquidGlassGroupContainer(spacing: 0) {
            if isExpanded {
                expandedPanel
            } else {
                collapsedCapsule
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 14)
    }

    // MARK: - Collapsed Floating Liquid Glass Capsule

    private var collapsedCapsule: some View {
        Button {
            toggleExpanded()
        } label: {
            HStack(spacing: 8) {
                progressRingIndicator(size: 19)

                Text(collapsedHeadline)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ChatTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if totalCount > 0 {
                    Text(verbatim: "\(completedCount)/\(totalCount)")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(ChatTheme.secondaryText)
                        .fixedSize()
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(ChatTheme.tertiaryText)
            }
            .padding(.leading, 10)
            .padding(.trailing, 12)
            .frame(minHeight: 38)
            .modifier(PlanGlassMorphSurfaceModifier(isExpanded: false, namespace: glassNamespace))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(plan.goal)
        .accessibilityValue("\(completedCount)/\(totalCount)")
    }

    // MARK: - Expanded Liquid Glass Plan Panel

    private var expandedPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                toggleExpanded()
            } label: {
                HStack(spacing: 9) {
                    progressRingIndicator(size: 22)

                    Text(plan.goal)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(ChatTheme.primaryText)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 6)

                    if totalCount > 0 {
                        Text(verbatim: "\(completedCount)/\(totalCount)")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(ChatTheme.secondaryText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(ChatTheme.composerControlFill, in: Capsule())
                            .fixedSize()
                    }

                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ChatTheme.tertiaryText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Crisp 3pt progress track
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(ChatTheme.composerControlFill)
                    Capsule()
                        .fill(accentColor)
                        .frame(width: max(progressFraction > 0 ? 6 : 0, geo.size.width * progressFraction))
                }
            }
            .frame(height: 3)

            if !plan.steps.isEmpty {
                ViewThatFits(in: .vertical) {
                    stepsList
                    ScrollView(.vertical, showsIndicators: true) {
                        stepsList
                    }
                    .frame(maxHeight: 240)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PlanGlassMorphSurfaceModifier(isExpanded: true, namespace: glassNamespace))
    }

    private var stepsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(plan.steps) { step in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: stepIcon(step.status))
                        .foregroundStyle(stepColor(step.status))
                        .font(.system(size: 12.5))
                        .padding(.top, 1.5)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title)
                            .font(.system(size: 12.5, weight: step.status == .inProgress ? .semibold : .regular))
                            .strikethrough(step.status == .completed || step.status == .skipped)
                            .foregroundStyle(
                                (step.status == .completed || step.status == .skipped)
                                    ? ChatTheme.secondaryText
                                    : ChatTheme.primaryText
                            )
                        if let notes = step.notes, !notes.isEmpty {
                            Text(notes)
                                .font(.system(size: 11.5))
                                .foregroundStyle(ChatTheme.secondaryText)
                        }
                    }

                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Progress Ring (Non-Glass Indicator Inside Glass Surface)

    @ViewBuilder
    private func progressRingIndicator(size: CGFloat) -> some View {
        if isAllCompleted {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: size * 0.88, weight: .semibold))
                .foregroundStyle(.green)
                .frame(width: size, height: size)
        } else if hasBlockedStep {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: size * 0.84, weight: .semibold))
                .foregroundStyle(.red)
                .frame(width: size, height: size)
        } else {
            ZStack {
                Circle()
                    .stroke(ChatTheme.composerControlFill, lineWidth: 2.2)
                Circle()
                    .trim(from: 0, to: max(0.06, progressFraction))
                    .stroke(
                        accentColor,
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                Circle()
                    .fill(accentColor)
                    .frame(width: size * 0.28, height: size * 0.28)
            }
            .frame(width: size, height: size)
        }
    }

    private func toggleExpanded() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
            isExpanded.toggle()
        }
        onExpandedChanged?(isExpanded)
    }

    private func stepIcon(_ status: PlanStepStatus) -> String {
        switch status {
        case .pending: return "circle"
        case .inProgress: return "circle.dotted.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .blocked: return "exclamationmark.octagon.fill"
        case .skipped: return "minus.circle"
        }
    }

    private func stepColor(_ status: PlanStepStatus) -> Color {
        switch status {
        case .pending: return .secondary
        case .inProgress: return .accentColor
        case .completed: return .green
        case .blocked: return .red
        case .skipped: return .secondary
        }
    }
}

/// Shared Liquid Glass surface supporting native morphing between collapsed Capsule
/// and expanded continuous rounded panel.
private struct PlanGlassMorphSurfaceModifier: ViewModifier {
    let isExpanded: Bool
    let namespace: Namespace.ID

    private static let morphID = "plan-progress-glass-surface"

    func body(content: Content) -> some View {
        if isExpanded {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .glassEffectID(Self.morphID, in: namespace)
        } else {
            content
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID(Self.morphID, in: namespace)
        }
    }
}
