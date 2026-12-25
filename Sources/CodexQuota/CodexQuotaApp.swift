import AppKit
import Combine
import CoreText
import QuotaCore
import SwiftUI

@MainActor
struct CodexQuotaApp {
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let controller = CompactStatusController()
        application.delegate = controller
        withExtendedLifetime(controller) { application.run() }
    }
}

/// AppKit owns only the status item and popover; the existing SwiftUI model
/// and content remain the source of truth for quota information.
@MainActor
private final class CompactStatusController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = QuotaStore()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var observation: AnyCancellable?
    private var authenticationObservation: AnyCancellable?
    private var workspaceObservations = Set<AnyCancellable>()
    private var lastBadge: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: 32)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        item.button?.imagePosition = .imageOnly
        item.button?.imageScaling = .scaleNone
        popover.behavior = .transient
        popover.delegate = self
        let host = NSHostingController(rootView: QuotaPanel(model: model) { [weak self] in
            self?.popover.performClose(nil)
        })
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        observation = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.updateBadge() }
        }
        authenticationObservation = model.$pendingAuthentication.map { $0 != nil }.removeDuplicates().sink {
            [weak self] authenticating in
            // The system prompt can take focus. Keep the popover attached during that handoff.
            self?.popover.behavior = authenticating ? .applicationDefined : .transient
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
        ] {
            workspace.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.model.cancelResetInteraction() }
                .store(in: &workspaceObservations)
        }
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let window = self.popover.contentViewController?.view.window,
                      notification.object as? NSWindow === window, !self.model.authenticating
                else {
                    return
                }
                self.model.cancelResetInteraction()
            }
            .store(in: &workspaceObservations)
        updateBadge()
    }

    private func updateBadge() {
        guard let item = statusItem, let button = item.button else {
            return
        }
        let text = QuotaPresentation.compactStatusText(snapshot: model.snapshot, stale: model.stale)
        guard text != lastBadge else {
            return
        }
        lastBadge = text
        let typography = BadgeTypography(text: text)
        let itemWidth = typography.itemWidth
        let imageWidth = itemWidth - QuotaPresentation.outerPadding
        let fraction = model.stale ? nil : model.snapshot.map { CGFloat($0.remainingPercent) / 100 }
        let image = NSImage(size: NSSize(width: imageWidth, height: BadgeTypography.height), flipped: false) { _ in
            let center = typography.gaugeCenter
            let radius = typography.gaugeRadius
            let ring = NSBezierPath(
                ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            )
            NSColor.black.withAlphaComponent(0.35).setStroke()
            ring.lineWidth = BadgeTypography.strokeWidth
            ring.stroke()
            if let fraction, fraction > 0 {
                let arc = NSBezierPath()
                arc.appendArc(
                    withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - fraction * 360, clockwise: true
                )
                arc.lineWidth = BadgeTypography.strokeWidth
                arc.lineCapStyle = .round
                NSColor.black.setStroke()
                arc.stroke()
            }
            if let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.textMatrix = .identity
                context.textPosition = CGPoint(
                    x: QuotaPresentation.gaugeWidth + QuotaPresentation.badgeGap, y: typography.baselineY
                )
                CTLineDraw(typography.line, context)
                context.restoreGState()
            }
            return true
        }
        image.isTemplate = true
        item.length = itemWidth
        button.image = image
        button.title = ""
        button.setAccessibilityLabel("Codex Gauge: \(model.statusText) quota remaining")
        button.toolTip = "Codex Gauge: \(model.statusText) quota remaining"
    }

    func popoverWillClose(_ notification: Notification) {
        model.cancelResetInteraction()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.cancelResetInteraction()
        return model.resetting ? .terminateCancel : .terminateNow
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }
        guard let button = statusItem?.button else {
            return
        }
        model.refreshIfOlderThan(60)
        if let view = popover.contentViewController?.view {
            popover.contentSize = view.fittingSize
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
}

struct QuotaPanel: View {
    @ObservedObject var model: QuotaStore
    var onClosePopover: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingSettings = false
    @FocusState private var settingsButtonFocused: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            quotaContent
                .disabled(showingSettings)
                .allowsHitTesting(!showingSettings)
                .accessibilityHidden(showingSettings)
            // The modal backdrop consumes the dismissing click rather than
            // letting it reach a quota, refresh, or quit control underneath.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: closeSettings)
                .allowsHitTesting(showingSettings)
                .accessibilityHidden(true)
            // Keep the glass surface mounted. Animate only its visual presentation,
            // never the hierarchy or native keyboard-focus handoff.
            ResetSettingsLayer(model: model, isPresented: showingSettings, onClose: closeSettings)
                .padding(8)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16)) { layer in
                    layer.opacity(showingSettings ? 1 : 0)
                        .offset(y: showingSettings || reduceMotion ? 0 : 6)
                }
                .disabled(!showingSettings)
                .allowsHitTesting(showingSettings)
                .accessibilityHidden(!showingSettings)
                .zIndex(1)
        }
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand {
            Self.handleEscape(
                model: model, showingSettings: showingSettings,
                closeSettings: closeSettings, closePopover: onClosePopover
            )
        }
        .onDisappear {
            model.cancelResetInteraction()
            showingSettings = false
        }
    }

    private var quotaContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("CODEX GAUGE")
                        .font(.caption2.weight(.semibold)).tracking(1.2)
                        .foregroundStyle(.secondary)
                    Text(model.snapshot?.plan ?? "Codex")
                        .font(.title3.weight(.semibold))
                }
                Spacer()
                if model.refreshing || model.resetting {
                    ProgressView().controlSize(.small).padding(.top, 3)
                } else {
                    Image(systemName: "gauge.medium").font(.title2).foregroundStyle(.secondary)
                }
            }
            if let snapshot = model.snapshot {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("\(snapshot.remainingPercent)%")
                            .font(.system(size: 44, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("remaining").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(model.displayStatus)
                        .font(.caption)
                        .foregroundStyle(
                            model.stale || snapshot.ordinaryUsageAllowed == false ? Color.orange : Color.secondary
                        )
                }
                Divider()
                ForEach(Array(snapshot.windows.enumerated()), id: \.offset) { _, window in
                    WindowRow(
                        window: window, now: model.now, stale: model.stale,
                        verifiedResetRefresh: model.verifiedResetRefresh
                    )
                }
                Divider()
                ResetCreditsSection(model: model).id(snapshot.accountID)
            } else {
                Text(model.refreshing ? "Reading your account…" : "Quota unavailable")
                    .font(.headline)
                Text("Uses the signed-in Codex CLI. No API key needed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ResetFeedback(model: model)
            if model.authenticating {
                ResetAuthenticationStatus(model: model)
            }
            if let errorMessage = model.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if let fetchedAt = model.fetchedAt {
                        Text("Updated \(fetchedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                    } else {
                        Text("Not yet updated").font(.caption)
                    }
                    Text("Refreshes every 5 min").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.refreshing || model.resetting)
                .help("Read current Codex quota")
            }
            HStack {
                Link("Usage dashboard", destination: URL(string: "codex://settings/account")!)
                    .font(.caption)
                    .help("Open ChatGPT desktop settings, then choose Usage & billing")
                Spacer()
                Button(action: openSettings) { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
                    .help("Settings")
                    .focused($settingsButtonFocused)
                    .onKeyPress(.return, phases: .down) { _ in
                        openSettings()
                        return .handled
                    }
                    .disabled(model.authenticating || model.resetting)
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(model.resetting)
            }
        }
        .padding(16)
    }

    static func handleEscape(
        model: QuotaStore, showingSettings: Bool,
        closeSettings: () -> Void, closePopover: () -> Void
    ) {
        if showingSettings {
            closeSettings()
        } else if model.authenticating || model.resetConfirmation != nil {
            model.cancelResetInteraction()
        } else {
            closePopover()
        }
    }

    private func openSettings() {
        guard !model.authenticating, !model.resetting else {
            return
        }
        guard !showingSettings else {
            return
        }
        model.cancelResetInteraction()
        settingsButtonFocused = false
        showingSettings = true
    }

    private func closeSettings() {
        model.cancelResetInteraction()
        showingSettings = false
        Task { @MainActor in
            await Task.yield()
            if !showingSettings {
                settingsButtonFocused = true
            }
        }
    }
}

/// Account-reported reset credits. Redemption is explicitly confirmed per credit.
private struct ResetCreditsSection: View {
    @ObservedObject var model: QuotaStore
    private var summary: ResetCreditSummary? {
        model.snapshot?.resetCredits
    }

    private func expirationText(_ credit: ResetCredit) -> String {
        credit.expiration.countdownText(at: model.now)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Reset credits", systemImage: "arrow.counterclockwise.circle")
                    .font(.subheadline.weight(.medium))
                Spacer()
                if let summary {
                    Text("\(summary.availableCount) available")
                        .font(.subheadline.weight(.medium)).monospacedDigit()
                        .foregroundStyle(model.stale ? Color.secondary : Color.primary)
                } else {
                    Text("Unavailable").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let summary {
                if !summary.visibleCredits.isEmpty {
                    Text("For the signed-in Codex account. Using a credit is irreversible.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(
                        "Anyone using this unlocked login can start a reset request. Use separate logins on shared Macs and lock your screen when you step away."
                    )
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(summary.visibleCredits.enumerated()), id: \.offset) { index, credit in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Credit \(index + 1) · \(credit.title)").font(.caption.weight(.medium))
                            Text(expirationText(credit))
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        let action = model.isRetry(credit) ? "Retry" : "Use"
                        let enabled = model.canRequestReset(credit)
                        ResetActionButton("\(action)…", enabled: enabled) { model.requestReset(credit) }
                            .accessibilityLabel(
                                "\(action) credit \(index + 1), \(credit.title), \(expirationText(credit))"
                            )
                    }
                    .id(credit.id)
                }
                if summary.missingDetailCount > 0 {
                    Text(
                        "Expiration details unavailable for \(summary.missingDetailCount) credit\(summary.missingDetailCount == 1 ? "" : "s")."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.hasUnconfirmedReset {
                Label(
                    "Reset outcome unconfirmed. Check Usage & billing before using another credit or retrying.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let confirmation = model.resetConfirmation {
                ResetHoldConfirmation(model: model, selection: confirmation)
            }
            if model.resetting {
                ResetSubmissionStatus(afterHold: model.resetHoldCompleted)
            }
        }
    }
}

struct ResetActionButton: View {
    let title: String
    let enabled: Bool
    let action: () -> Void

    init(_ title: String, enabled: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.enabled = enabled
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .disabled(!enabled)
            // Return applies only when this button has keyboard focus.
            .onKeyPress(.return, phases: .down) { _ in
                guard enabled else {
                    return .ignored
                }
                action()
                return .handled
            }
    }
}

private struct WindowRow: View {
    let window: QuotaWindow
    let now: Date
    let stale: Bool
    let verifiedResetRefresh: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color {
        if stale {
            return .secondary
        }
        if window.remainingPercent <= 10 {
            return .red
        }
        if window.remainingPercent <= 25 {
            return .orange
        }
        return .green
    }

    private var resetText: String {
        guard let reset = window.resetsAt else {
            return "Reset time unavailable"
        }
        guard let countdown = QuotaPresentation.countdownText(until: reset, from: now) else {
            return "Reset time passed · awaiting refresh"
        }
        return "Resets in \(countdown)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(window.label).font(.subheadline.weight(.medium))
                Spacer()
                Text("\(window.remainingPercent)% left").font(.subheadline).monospacedDigit()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.16))
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(window.remainingPercent) / 100)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: verifiedResetRefresh)
                }
            }
            .frame(height: 7)
            .accessibilityLabel("\(window.remainingPercent) percent remaining")
            Text(resetText).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
