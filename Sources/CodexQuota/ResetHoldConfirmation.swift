import SwiftUI

struct ResetHoldConfirmation: View {
    @ObservedObject var model: QuotaStore
    let selection: ResetConfirmation
    @GestureState private var pressing = false
    @State private var startedPointerGesture = false
    @State private var holdingSpace = false
    @FocusState private var holdFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Credit \(selection.position) · \(selection.credit.title) · \(selection.credit.expiration.text)")
                .font(.caption.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Text("This consumes one credit on the signed-in Codex account and cannot be undone.")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            if !selection.isRetry {
                Text("If an earlier reset is still unconfirmed, verify it in Usage & billing first.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.reviewingAccessibleReset {
                Text("Review the credit above, then confirm when ready.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                ResetActionButton(
                    selection.isRetry ? "Confirm retry" : "Confirm reset", enabled: !model.refreshing
                ) { model.confirmAccessibleReset() }
            } else {
                holdControl
                ResetActionButton("Review keyboard or VoiceOver confirmation", enabled: !model.refreshing) {
                    model.reviewAccessibleReset()
                }
                .font(.caption)
            }
            ResetActionButton("Cancel") { model.cancelResetInteraction() }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private var holdControl: some View {
        HStack(spacing: 8) {
            TimelineView(.animation(paused: model.resetHoldStartedAt == nil)) { _ in
                let fraction =
                    model.resetHoldStartedAt.map {
                        min(1, max(0, $0.duration(to: .now) / QuotaStore.resetHoldDuration))
                    } ?? 0
                ResetHoldProgress(fraction: fraction)
            }
            Text(selection.isRetry ? "Hold to retry reset" : "Hold to use one credit")
                .font(.caption.weight(.semibold))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($pressing) { _, state, _ in state = true }
                .onChanged { _ in
                    guard !startedPointerGesture, !holdingSpace else {
                        return
                    }
                    startedPointerGesture = true
                    model.beginResetHold()
                }
                .onEnded { _ in endPointerHold() }
        )
        .onHover { inside in
            if !inside, startedPointerGesture {
                model.cancelResetHold()
            }
        }
        .onChange(of: pressing) { _, active in
            if !active {
                endPointerHold()
            }
        }
        .focusable(interactions: .activate)
        .focused($holdFocused)
        .onKeyPress(.space, phases: [.down, .repeat, .up]) { event in
            switch event.phase {
            case .down:
                if !holdingSpace, !startedPointerGesture, model.beginResetHold() != nil {
                    holdingSpace = true
                }
            case .up:
                endKeyboardHold()
            default:
                break
            }
            return .handled
        }
        .onChange(of: holdFocused) { _, focused in
            if !focused {
                endKeyboardHold()
                if startedPointerGesture {
                    model.cancelResetHold()
                }
            }
        }
        .onDisappear {
            endPointerHold()
            endKeyboardHold()
        }
        .disabled(model.refreshing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(selection.isRetry ? "Hold to retry reset" : "Hold to use one credit")
        .accessibilityHint("Hold Space for one and a half seconds, or use the VoiceOver confirmation below.")
    }

    private func endPointerHold() {
        guard startedPointerGesture else {
            return
        }
        startedPointerGesture = false
        model.cancelResetHold()
    }

    private func endKeyboardHold() {
        guard holdingSpace else {
            return
        }
        holdingSpace = false
        model.cancelResetHold()
    }
}

private struct ResetHoldProgress: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let fraction: Double
    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.4), lineWidth: 2)
            Circle().trim(from: 0, to: fraction)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 18, height: 18)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: fraction == 0)
    }
}

struct ResetSubmissionStatus: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showRing = true
    let afterHold: Bool

    var body: some View {
        HStack(spacing: 8) {
            if reduceMotion {
                Image(systemName: "hourglass").accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.small)
                    .opacity(afterHold && showRing ? 0 : 1)
                    .overlay {
                        if afterHold && showRing {
                            ResetHoldProgress(fraction: 1)
                                .transition(.scale(scale: 1.2).combined(with: .opacity))
                        }
                    }
                    .accessibilityHidden(true)
            }
            Text("Applying reset…")
        }
        .font(.caption)
        .task {
            guard afterHold, !reduceMotion else {
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(45))
            } catch {
                return
            }
            withAnimation(.easeOut(duration: 0.14)) { showRing = false }
        }
    }
}
