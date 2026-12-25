import Foundation
import QuotaCore
import SwiftUI

if CommandLine.arguments.contains("--check") {
    do {
        let snapshot = try CodexQuotaClient().readQuota()
        print("\(snapshot.plan ?? "Unknown plan"): \(snapshot.remainingPercent)% remaining")
        for window in snapshot.windows {
            print(
                "\(window.label): \(window.remainingPercent)% remaining; reset \(window.resetsAt?.formatted(date: .abbreviated, time: .shortened) ?? "unknown")"
            )
        }
        if let resets = snapshot.resetCredits {
            print("Reset credits: \(resets.availableCount) available")
            for credit in resets.visibleCredits {
                print("  \(credit.title): \(credit.expiration.text)")
            }
            if resets.missingDetailCount > 0 {
                print("  Details unavailable for \(resets.missingDetailCount) credits")
            }
        } else {
            print("Reset credits: unavailable")
        }
        if snapshot.ordinaryUsageAllowed == false {
            print("Included usage blocked by account")
        }
    } catch {
        let message = (error as? QuotaError)?.localizedDescription ?? "Unable to read Codex quota."
        fputs("Quota read failed: \(message)\n", stderr)
        exit(1)
    }
} else {
    MainActor.assumeIsolated { CodexQuotaApp.main() }
}
