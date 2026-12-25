import CoreFoundation
import Foundation
import LocalAuthentication

enum ResetAuthenticationResult {
    case approved, cancelled, unavailable, denied
}

@MainActor
protocol ResetAuthentication: AnyObject {
    func evaluate(reason: String) async -> ResetAuthenticationResult
    func invalidate()
}

@MainActor
final class DeviceOwnerAuthentication: ResetAuthentication {
    private let context = LAContext()

    func evaluate(reason: String) async -> ResetAuthenticationResult {
        context.touchIDAuthenticationAllowableReuseDuration = 0
        let policy = LAPolicy.deviceOwnerAuthentication
        guard context.canEvaluatePolicy(policy, error: nil) else {
            return .unavailable
        }
        do {
            return try await context.evaluatePolicy(policy, localizedReason: reason) ? .approved : .denied
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .systemCancel, .appCancel:
                return .cancelled
            case .notInteractive, .passcodeNotSet, .biometryNotAvailable:
                return .unavailable
            default:
                return .denied
            }
        } catch {
            return .denied
        }
    }

    func invalidate() {
        context.invalidate()
    }
}

enum ResetAuthenticationPreference {
    static let key = "RequireDeviceAuthenticationForReset"

    static func isRequired(in defaults: UserDefaults) -> Bool {
        guard let stored = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(stored) == CFBooleanGetTypeID()
        else {
            return true
        }
        return stored.boolValue
    }
}
