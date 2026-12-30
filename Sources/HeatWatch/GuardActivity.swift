import SwiftUI
import HeatWatchCore

/// Row IDs the user expanded to read the full target and reason, and whether older rows show.
@MainActor
private final class ExpandedGuardRows: ObservableObject {
    @Published var ids: Set<Int> = []
    @Published var showsAll = false

    func toggle(_ id: Int) {
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
    }
}

/// Guardrail history for the settings popover: trigger, target, outcome, undo, and exceptions.
/// It takes the log and callbacks, so it renders the same way in the app and in checks.
struct GuardActivitySection: View {
    let log: GuardActivityLog
    let guardsOn: Bool
    @Binding var exemptNames: Set<String>
    let undo: (Int) -> Void
    let allow: (Int) -> Void
    @StateObject private var expanded = ExpandedGuardRows()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let recentCount = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if log.events.isEmpty {
                // The toggles above already show the off state, so only an active guard needs a status line.
                if guardsOn {
                    Text("No actions yet")
                        .font(TypeRamp.caption)
                        .foregroundStyle(Theme.mutedText(scheme))
                }
            } else {
                Text("This session")
                    .font(TypeRamp.caption.weight(.medium))
                    .foregroundStyle(Theme.mutedText(scheme))
                    .accessibilityAddTraits(.isHeader)
                // The popover owns the only scroll area.
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(expanded.showsAll ? log.events : Array(log.events.prefix(Self.recentCount))) { event in
                        row(event)
                    }
                }
                if log.events.count > Self.recentCount {
                    Button(expanded.showsAll ? "Show recent" : "Show all \(log.events.count)") {
                        expanded.showsAll.toggle()
                    }
                    .controlSize(.small)
                }
            }
            if !exemptNames.isEmpty {
                exceptions
            }
        }
    }

    private func tone(_ event: GuardEvent) -> Color {
        if event.failed { return Theme.crimson(scheme) }
        switch event.kind {
        case .throttled: return Theme.amber(scheme)
        case .paused: return Theme.coral(scheme)
        case .restored: return Theme.emerald(scheme)
        }
    }

    /// Compact by default: what happened to which app, then when and why.
    /// The summary is a button, so click, Space, or VoiceOver expands it to the full target, reason, outcome, and PID.
    private func row(_ event: GuardEvent) -> some View {
        let open = expanded.ids.contains(event.id)
        let time = event.date.formatted(date: .omitted, time: .shortened)
        let pid = event.pid.map { "PID \($0). " } ?? ""
        let full = "\(event.title) \(event.target) at \(time). Why: \(event.trigger) \(pid)\(event.outcome)"
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                // Reduce Motion keeps only the fade of the detail text.
                withAnimation(reduceMotion ? nil : Motion.enter) { expanded.toggle(event.id) }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Circle()
                            .fill(tone(event))
                            .frame(width: 6, height: 6)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                        Text(event.title)
                            .font(TypeRamp.caption.weight(.semibold))
                            .foregroundStyle(tone(event))
                            .fixedSize()
                        Text(event.target)
                            .font(TypeRamp.caption.weight(.medium))
                            .lineLimit(open ? nil : 1)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(IconSize.disclosure)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    Text("\(Text(time).font(TypeRamp.readoutSmall))  \(Text(event.trigger).font(TypeRamp.caption))")
                    .foregroundStyle(Theme.mutedText(scheme))
                    .lineLimit(open ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 12)
                    if open {
                        Text(pid + event.outcome)
                            .font(TypeRamp.caption)
                            .foregroundStyle(Theme.mutedText(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 12)
                            .transition(reduceMotion ? .opacity.animation(Motion.reducedFade) : .opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Show less" : full)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(full)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint(open ? "Show less" : "Show more")
            .accessibilityAddTraits(.isButton)

            if event.undo != nil {
                HStack(spacing: 6) {
                    Button(event.kind == .paused ? "Resume" : "Undo") {
                        undo(event.id)
                    }
                    .help(event.kind == .paused ? "Resume \(event.target)" : "Undo this action")
                    .accessibilityLabel("\(event.kind == .paused ? "Resume" : "Undo") \(event.target)")
                    .accessibilityHint(event.kind == .paused ? "Resumes paused processes for \(event.target)" : "Reverses the automatic guardrail action")
                    Button("Always allow") {
                        allow(event.id)
                    }
                    .help("Undo and never act on \(event.target) again")
                    .accessibilityLabel("Always allow \(event.target)")
                    .accessibilityHint("Exempts \(event.target) from future guardrail actions and reverses this action")
                }
                .controlSize(.regular)
                .padding(.leading, 12)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.popoverWell(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var exceptions: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Never act on")
                .font(TypeRamp.caption.weight(.medium))
                .foregroundStyle(Theme.mutedText(scheme))
                .help("Applies to every process with this name.")
                .accessibilityAddTraits(.isHeader)
            ForEach(exemptNames.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { name in
                HStack(spacing: 6) {
                    Text(name)
                        .font(TypeRamp.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(name)
                    Spacer(minLength: 4)
                    Button {
                        exemptNames.remove(name)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.mutedText(scheme))
                    .help("Let guardrails act on \(name) again")
                    .accessibilityLabel("Remove exception for \(name)")
                    .accessibilityHint("Allows automatic guardrails to act on \(name) again")
                }
            }
        }
    }
}
