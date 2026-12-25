import Foundation
import QuotaCore
import SwiftUI

struct ResetConfirmation {
    let request: ResetRequest
    let credit: ResetCredit
    let position: Int
    let isRetry: Bool
}

struct PendingResetAuthentication {
    enum Purpose {
        case spend(ResetConfirmation)
        case disableRequirement

        var reason: String {
            switch self {
            case .spend(let selection):
                if selection.isRetry {
                    return "Retry spending one Codex reset credit on the signed-in account."
                }
                return "Spend one Codex reset credit on the signed-in account."
            case .disableRequirement:
                return "Turn off device authentication for Codex Quota reset credits."
            }
        }
    }

    let id = UUID()
    let purpose: Purpose
    let authentication: any ResetAuthentication
}

private struct AttemptID: Hashable {
    let account: String
    let credit: String
}

@MainActor
final class QuotaStore: ObservableObject {
    @Published private(set) var snapshot: QuotaSnapshot?
    @Published private(set) var fetchedAt: Date?
    @Published private(set) var errorMessage: String?
    @Published private(set) var refreshing = false
    @Published private(set) var resetting = false
    @Published private(set) var verifiedResetRefresh = 0
    @Published private(set) var authenticationRequired: Bool
    @Published private(set) var pendingAuthentication: PendingResetAuthentication?
    var authenticating: Bool {
        pendingAuthentication != nil
    }

    @Published private(set) var resetConfirmation: ResetConfirmation?
    @Published private(set) var reviewingAccessibleReset = false
    @Published private(set) var resetHoldStartedAt: ContinuousClock.Instant?
    @Published private(set) var resetHoldCompleted = false
    static let resetHoldDuration: Duration = .milliseconds(1500)
    private var resetHold: Task<Void, Never>?
    @Published private(set) var resetMessage: String?
    @Published private(set) var resetMessageIsWarning = false
    @Published private(set) var resetMessageIsDismissible = false
    private var resetMessageExpiry: Task<Void, Never>?
    private let cancellationNoticeDuration: Duration
    // Memory only. A refresh, even one with no credit details, cannot prove an outcome.
    @Published private var unresolved = [AttemptID: ResetRequest]()
    var hasUnconfirmedReset: Bool {
        guard let account = snapshot?.accountID else {
            return false
        }
        return unresolved.keys.contains { $0.account == account }
    }

    @Published private(set) var now: Date
    private let readQuota: @Sendable () throws -> QuotaSnapshot
    private let redeem: @Sendable (ResetRequest) throws -> ResetOutcome
    private let makeAuthentication: @MainActor () -> any ResetAuthentication
    private let saveAuthenticationRequirement: (Bool) -> Void
    private let clock: @Sendable () -> Date
    private var timer: Timer?
    private var lastAttempt: Date?

    init(
        readQuota: @escaping @Sendable () throws -> QuotaSnapshot = { try CodexQuotaClient().readQuota() },
        redeem: @escaping @Sendable (ResetRequest) throws -> ResetOutcome = { try CodexQuotaClient().redeem($0) },
        makeAuthentication: @escaping @MainActor () -> any ResetAuthentication = { DeviceOwnerAuthentication() },
        authenticationRequired: Bool = ResetAuthenticationPreference.isRequired(in: .standard),
        saveAuthenticationRequirement: @escaping (Bool) -> Void = {
            UserDefaults.standard.set($0, forKey: ResetAuthenticationPreference.key)
        },
        clock: @escaping @Sendable () -> Date = { Date() },
        automaticallyRefresh: Bool = true,
        cancellationNoticeDuration: Duration = .seconds(5)
    ) {
        self.readQuota = readQuota
        self.redeem = redeem
        self.makeAuthentication = makeAuthentication
        self.authenticationRequired = authenticationRequired
        self.saveAuthenticationRequirement = saveAuthenticationRequirement
        self.clock = clock
        self.cancellationNoticeDuration = cancellationNoticeDuration
        self.now = clock()
        guard automaticallyRefresh else {
            return
        }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Task { @MainActor [weak self] in self?.refresh() }
    }

    var stale: Bool {
        isStale(at: now)
    }

    var statusText: String {
        QuotaPresentation.statusText(snapshot: snapshot, stale: stale)
    }

    var displayStatus: String {
        if resetting {
            return "Applying reset…"
        }
        if refreshing {
            return "Refreshing…"
        }
        if stale, snapshot != nil {
            return "Stale · last known quota"
        }
        if snapshot == nil {
            return "Quota unavailable"
        }
        if snapshot?.ordinaryUsageAllowed == false {
            return "Included usage blocked"
        }
        return "Account-reported quota"
    }

    @discardableResult
    func tick() -> Task<Void, Never>? {
        now = clock()
        if lastAttempt.map({ now.timeIntervalSince($0) >= 300 }) ?? true {
            return refresh()
        }
        return nil
    }

    @discardableResult
    func refreshIfOlderThan(_ age: TimeInterval) -> Task<Void, Never>? {
        now = clock()
        if lastAttempt.map({ now.timeIntervalSince($0) >= age }) ?? true {
            return refresh()
        }
        return nil
    }

    func isRetry(_ credit: ResetCredit) -> Bool {
        guard let account = snapshot?.accountID, let id = credit.id else {
            return false
        }
        return unresolved[AttemptID(account: account, credit: id)] != nil
    }

    private func eligibleRequest(_ credit: ResetCredit, at date: Date) -> ResetRequest? {
        guard !isStale(at: date), !refreshing, !resetting, !authenticating, resetConfirmation == nil,
              let snapshot, let account = snapshot.accountID, !account.isEmpty,
              let id = credit.id, snapshot.resetCredits?.uniqueCredit(id: id) == credit
        else {
            return nil
        }
        let request =
            unresolved[AttemptID(account: account, credit: id)]
                ?? ResetRequest(accountID: account, creditID: id, expiration: credit.expiration)
        return snapshot.canRedeem(request, at: date) ? request : nil
    }

    func canRequestReset(_ credit: ResetCredit) -> Bool {
        eligibleRequest(credit, at: clock()) != nil
    }

    @discardableResult
    func requestReset(_ credit: ResetCredit) -> Task<Void, Never>? {
        guard let request = eligibleRequest(credit, at: clock()),
              let index = snapshot?.resetCredits?.visibleCredits.firstIndex(of: credit)
        else {
            return nil
        }
        clearResetMessage()
        resetHoldCompleted = false
        let selection = ResetConfirmation(
            request: request, credit: credit, position: index + 1, isRetry: isRetry(credit)
        )
        if authenticationRequired {
            return authenticate(.spend(selection))
        }
        resetConfirmation = selection
        return nil
    }

    func enableResetAuthentication() {
        guard !authenticationRequired, !resetting else {
            return
        }
        cancelResetInteraction()
        authenticationRequired = true
        saveAuthenticationRequirement(true)
        clearResetMessage()
    }

    @discardableResult
    func requestDisableAuthentication() -> Task<Void, Never>? {
        guard authenticationRequired, !authenticating, !resetting else {
            return nil
        }
        clearResetMessage()
        return authenticate(.disableRequirement)
    }

    func cancelResetAuthentication() {
        guard let pending = pendingAuthentication else {
            return
        }
        pendingAuthentication = nil
        pending.authentication.invalidate()
    }

    func cancelResetInteraction() {
        cancelResetAuthentication()
        cancelResetHold()
        reviewingAccessibleReset = false
        resetConfirmation = nil
        resetHoldCompleted = false
    }

    private func authenticate(_ purpose: PendingResetAuthentication.Purpose) -> Task<Void, Never> {
        let pending = PendingResetAuthentication(purpose: purpose, authentication: makeAuthentication())
        pendingAuthentication = pending
        return Task { [weak self] in
            guard self?.pendingAuthentication?.id == pending.id else {
                return
            }
            let result = await pending.authentication.evaluate(reason: purpose.reason)
            guard let self, self.pendingAuthentication?.id == pending.id else {
                return
            }
            self.cancelResetAuthentication()
            switch result {
            case .approved:
                guard self.authenticationRequired else {
                    return
                }
                switch purpose {
                case .spend(let selection):
                    await self.submitReset(selection)?.value
                case .disableRequirement:
                    self.authenticationRequired = false
                    self.saveAuthenticationRequirement(false)
                }
            case .cancelled:
                self.showResetMessage(
                    "Device authentication canceled. No changes were made.",
                    warning: true,
                    dismissible: true
                )
            case .unavailable:
                self.showResetMessage("Device authentication is unavailable. No changes were made.", warning: true)
            case .denied:
                self.showResetMessage("Device authentication failed. No changes were made.", warning: true)
            }
        }
    }

    /// Only benign cancellation notices may disappear automatically. Errors and
    /// uncertain redemption outcomes must stay visible until the existing reset flow clears them.
    private func showResetMessage(_ message: String, warning: Bool, dismissible: Bool = false) {
        clearResetMessage()
        resetMessage = message
        resetMessageIsWarning = warning
        resetMessageIsDismissible = dismissible
        guard dismissible else {
            return
        }
        let duration = cancellationNoticeDuration
        resetMessageExpiry = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard !Task.isCancelled else {
                return
            }
            self?.dismissResetMessage()
        }
    }

    func dismissResetMessage() {
        guard resetMessageIsDismissible else {
            return
        }
        clearResetMessage()
    }

    private func clearResetMessage() {
        resetMessageExpiry?.cancel()
        resetMessageExpiry = nil
        resetMessage = nil
        resetMessageIsWarning = false
        resetMessageIsDismissible = false
    }

    private func isStale(at date: Date) -> Bool {
        guard let fetchedAt else {
            return true
        }
        return QuotaPresentation.isStale(retrievedAt: fetchedAt, now: date, failed: errorMessage != nil)
    }

    private func matches(_ selection: ResetConfirmation, in quota: QuotaSnapshot?, at date: Date) -> Bool {
        guard let credits = quota?.resetCredits?.visibleCredits,
              credits.indices.contains(selection.position - 1), credits[selection.position - 1] == selection.credit
        else {
            return false
        }
        return quota?.canRedeem(selection.request, at: date) == true
    }

    @discardableResult
    func beginResetHold() -> Task<Void, Never>? {
        guard !authenticationRequired, !authenticating, !refreshing, !resetting,
              !reviewingAccessibleReset, resetHold == nil, let selection = resetConfirmation
        else {
            return nil
        }
        let started = ContinuousClock.now
        resetHoldStartedAt = started
        let task = Task { [weak self] in
            do {
                try await Task.sleep(until: started.advanced(by: Self.resetHoldDuration), clock: .continuous)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.authenticationRequired, self.resetHoldStartedAt == started else {
                return
            }
            self.resetHold = nil
            self.resetHoldStartedAt = nil
            self.resetConfirmation = nil
            let submission = self.submitReset(selection)
            self.resetHoldCompleted = submission != nil
            await submission?.value
        }
        resetHold = task
        return task
    }

    func cancelResetHold() {
        resetHold?.cancel()
        resetHold = nil
        resetHoldStartedAt = nil
    }

    func reviewAccessibleReset() {
        guard !authenticationRequired, !refreshing, resetConfirmation != nil else {
            return
        }
        cancelResetHold()
        reviewingAccessibleReset = true
    }

    @discardableResult
    func confirmAccessibleReset() -> Task<Void, Never>? {
        guard !authenticationRequired, !authenticating, reviewingAccessibleReset,
              let selection = resetConfirmation
        else {
            return nil
        }
        reviewingAccessibleReset = false
        resetConfirmation = nil
        return submitReset(selection)
    }

    private func submitReset(_ confirmation: ResetConfirmation) -> Task<Void, Never>? {
        let date = clock()
        guard !resetting, !refreshing, !isStale(at: date), matches(confirmation, in: snapshot, at: date) else {
            showResetMessage(
                "The account or credit is no longer confirmed available. No reset was submitted.",
                warning: true
            )
            return nil
        }
        resetting = true
        clearResetMessage()
        fetchedAt = nil  // Old quota is no longer current if the redemption succeeds.
        let request = confirmation.request
        let identity = AttemptID(account: request.accountID, credit: request.creditID)
        let redeem = self.redeem
        return Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> Result<ResetOutcome, Error> in
                Result { try redeem(request) }
            }.value
            guard let self else {
                return
            }
            let verifiedAccount: String?
            switch result {
            case .success(let outcome):
                verifiedAccount = outcome == .reset ? request.accountID : nil
                self.unresolved[identity] = nil
                switch outcome {
                case .reset:
                    self.showResetMessage("Reset applied.", warning: false)
                case .alreadyRedeemed:
                    self.showResetMessage(
                        "This credit was already redeemed. Check Usage & billing for details.",
                        warning: true
                    )
                case .nothingToReset:
                    self.showResetMessage("No current quota window is eligible for a reset.", warning: true)
                case .noCredit:
                    self.showResetMessage("No available reset credits.", warning: true)
                }
            case .failure(let error):
                verifiedAccount = nil
                switch error as? QuotaError {
                case .resetNoLongerAvailable, .resetNotSubmitted:
                    // A rejected retry says nothing about the earlier submission.
                    self.showResetMessage(error.localizedDescription, warning: true)
                default:
                    self.unresolved[identity] = request
                }
                self.resetMessageIsWarning = true
            }
            self.resetting = false
            await self.refresh(afterVerifiedResetFor: verifiedAccount)?.value
        }
    }

    private func validateResetSelection(in quota: QuotaSnapshot?) {
        let selection: ResetConfirmation?
        if case .spend(let pending)? = pendingAuthentication?.purpose {
            selection = pending
        } else {
            selection = resetConfirmation
        }
        guard let selection, !matches(selection, in: quota, at: now) else {
            return
        }
        cancelResetInteraction()
        showResetMessage("The account or credit changed. No reset was submitted.", warning: true)
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        refresh(afterVerifiedResetFor: nil)
    }

    private func refresh(afterVerifiedResetFor account: String?) -> Task<Void, Never>? {
        guard !refreshing, !resetting else {
            return nil
        }
        now = clock()
        lastAttempt = now
        refreshing = true
        let readQuota = self.readQuota
        return Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> Result<QuotaSnapshot, Error> in
                Result { try readQuota() }
            }.value
            guard let self else {
                return
            }
            self.now = self.clock()
            switch result {
            case .success(let quota):
                if self.snapshot?.accountID != quota.accountID || quota.accountID == nil {
                    self.clearResetMessage()
                }
                self.validateResetSelection(in: quota)
                self.snapshot = quota
                if let account, quota.accountID == account {
                    self.verifiedResetRefresh += 1
                }
                self.fetchedAt = self.now
                self.errorMessage = nil
            case .failure(let error):
                self.validateResetSelection(in: nil)
                self.errorMessage = (error as? QuotaError)?.localizedDescription ?? "Unable to read Codex quota."
            }
            self.refreshing = false
        }
    }
}
