import AppKit
import SwiftUI

struct ResetSettingsLayer: View {
    @ObservedObject var model: QuotaStore
    let isPresented: Bool
    let onClose: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var closeFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        let content = VStack(alignment: .leading, spacing: 10) {
            HStack {
                ResetActionButton("Close", action: onClose).focused($closeFocused)
                Spacer()
                Text("Settings").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
            }
            Divider()
            Text("Reset authentication").font(.subheadline.weight(.semibold))
            Text(
                model.authenticationRequired
                    ? "On. macOS asks for device-owner approval each time you use or retry a reset credit."
                    : "Off. Hold to confirm each reset. Anyone using this login can redeem credits in the app."
            )
            .font(.caption).fixedSize(horizontal: false, vertical: true)
            if model.authenticationRequired {
                ResetActionButton("Turn Off…", enabled: !model.authenticating && !model.resetting) {
                    model.requestDisableAuthentication()
                }
                .accessibilityLabel("Turn off reset authentication")
            } else {
                ResetActionButton("Turn On", enabled: !model.resetting) { model.enableResetAuthentication() }
                    .accessibilityLabel("Turn on reset authentication")
            }
            if model.authenticating {
                ResetAuthenticationStatus(model: model)
            }
            ResetFeedback(model: model)
            Text("This setting applies to Codex Gauge. ChatGPT and the Codex CLI use their own sign-in.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(shape)
        .onTapGesture {}  // Absorb taps on the glass itself; the backdrop is only outside it.
        .focusSection()
        .task(id: isPresented) {
            await Task.yield()
            guard !Task.isCancelled else {
                return
            }
            closeFocused = isPresented
        }

        if reduceTransparency {
            content.background(Color(nsColor: .windowBackgroundColor), in: shape)
        } else {
            #if compiler(>=6.2)
                if #available(macOS 26.0, *) {
                    content.glassEffect(.regular, in: shape)
                } else {
                    content.background(.regularMaterial, in: shape)
                }
            #else
                content.background(.regularMaterial, in: shape)
            #endif
        }
    }
}

struct ResetAuthenticationStatus: View {
    @ObservedObject var model: QuotaStore

    var body: some View {
        HStack {
            Text("Waiting for macOS authentication…").font(.caption)
            Spacer()
            ResetActionButton("Cancel") { model.cancelResetInteraction() }
        }
    }
}

struct ResetFeedback: View {
    @ObservedObject var model: QuotaStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // A transparent group leaves no child for the parent stack when there is no notice.
        Group {
            if let message = model.resetMessage {
                HStack(alignment: .top, spacing: 6) {
                    Label(
                        message,
                        systemImage: model.resetMessageIsWarning ? "exclamationmark.triangle" : "checkmark.circle"
                    )
                    .font(.caption).foregroundStyle(model.resetMessageIsWarning ? Color.orange : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
                    if model.resetMessageIsDismissible {
                        Spacer(minLength: 0)
                        Button(action: model.dismissResetMessage) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss cancellation notice")
                        .help("Dismiss notice")
                    }
                }
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.resetMessage != nil)
    }
}
