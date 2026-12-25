import AppKit
import Foundation
import QuotaCore
import SwiftUI
import XCTest

@testable import CodexQuota

private final class FakeQuotaClient: @unchecked Sendable {
    private let lock = NSLock()
    private var reads: [Result<QuotaSnapshot, Error>]
    private var resets: [Result<ResetOutcome, Error>]
    private var _readCount = 0
    private var _requests: [ResetRequest] = []

    init(reads: [Result<QuotaSnapshot, Error>], resets: [Result<ResetOutcome, Error>] = []) {
        self.reads = reads
        self.resets = resets
    }

    var readCount: Int {
        lock.withLock { _readCount }
    }

    var requests: [ResetRequest] {
        lock.withLock { _requests }
    }

    func read() throws -> QuotaSnapshot {
        try lock.withLock {
            _readCount += 1
            guard !reads.isEmpty else {
                throw QuotaError.serverRejected
            }
            return try reads.removeFirst().get()
        }
    }

    func redeem(_ request: ResetRequest) throws -> ResetOutcome {
        try lock.withLock {
            _requests.append(request)
            guard !resets.isEmpty else {
                throw QuotaError.serverRejected
            }
            return try resets.removeFirst().get()
        }
    }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1000)

    func now() -> Date {
        lock.withLock { value }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { value.addTimeInterval(seconds) }
    }
}

@MainActor
private final class FakeResetAuthenticator {
    private(set) var attempts = [Attempt]()
    private let immediateResult: ResetAuthenticationResult?

    init(_ immediateResult: ResetAuthenticationResult? = .approved) {
        self.immediateResult = immediateResult
    }

    func makeAttempt() -> any ResetAuthentication {
        let attempt = Attempt(immediateResult: immediateResult)
        attempts.append(attempt)
        return attempt
    }

    @MainActor
    final class Attempt: ResetAuthentication {
        let immediateResult: ResetAuthenticationResult?
        private var result: CheckedContinuation<ResetAuthenticationResult, Never>?
        private var started: CheckedContinuation<Void, Never>?
        private(set) var reason: String?
        private(set) var invalidated = false

        init(immediateResult: ResetAuthenticationResult?) {
            self.immediateResult = immediateResult
        }

        func evaluate(reason: String) async -> ResetAuthenticationResult {
            self.reason = reason
            if let immediateResult {
                return immediateResult
            }
            return await withCheckedContinuation {
                result = $0
                started?.resume()
                started = nil
            }
        }

        func waitUntilStarted() async {
            if reason == nil {
                await withCheckedContinuation { started = $0 }
            }
        }

        func finish(_ outcome: ResetAuthenticationResult) {
            let continuation = result
            result = nil
            continuation?.resume(returning: outcome)
        }

        // Deliberately allow a late successful reply after invalidation.
        func invalidate() {
            invalidated = true
        }
    }
}

final class QuotaStoreTests: XCTestCase {
    private func snapshot(
        account: String = "fixture-account",
        credit: String = "fixture-credit",
        expires: String = "null",
        count: Int = 1,
        used: Int = 42,
        allowed: Bool = true
    ) throws -> QuotaSnapshot {
        try QuotaSnapshot.decode(
            Data(
                #"""
                {"result":{"accountId":"\#(account)","ordinaryUsageAllowed":\#(allowed),"rateLimits":{"primary":{"usedPercent":\#(used)}},"rateLimitResetCredits":{"availableCount":\#(count),"credits":[{"id":"\#(credit)","resetType":"codexRateLimits","status":"available","expiresAt":\#(expires)}]}}}
                """#.utf8
            )
        )
    }

    @MainActor
    private func store(
        _ client: FakeQuotaClient,
        clock: FakeClock = FakeClock(),
        authentication: FakeResetAuthenticator? = nil,
        authenticationRequired: Bool = true,
        saveAuthenticationRequirement: @escaping (Bool) -> Void = { _ in },
        cancellationNoticeDuration: Duration = .seconds(5)
    ) -> QuotaStore {
        let authentication = authentication ?? FakeResetAuthenticator()
        return QuotaStore(
            readQuota: { try client.read() },
            redeem: { try client.redeem($0) },
            makeAuthentication: { authentication.makeAttempt() },
            authenticationRequired: authenticationRequired,
            saveAuthenticationRequirement: saveAuthenticationRequirement,
            clock: { clock.now() },
            automaticallyRefresh: false,
            cancellationNoticeDuration: cancellationNoticeDuration
        )
    }

    @MainActor
    func testFailedReadPreservesLastQuotaButMarksItStale() async throws {
        let first = try snapshot()
        let client = FakeQuotaClient(reads: [.success(first), .failure(QuotaError.timedOut)])
        let sut = store(client)

        XCTAssertEqual(sut.statusText, "—")
        XCTAssertTrue(sut.stale)
        XCTAssertEqual(sut.displayStatus, "Quota unavailable")
        await sut.refresh()?.value
        XCTAssertEqual(sut.statusText, "58%")
        XCTAssertFalse(sut.stale)
        XCTAssertNil(sut.errorMessage)
        await sut.refresh()?.value
        XCTAssertEqual(sut.snapshot, first)
        XCTAssertTrue(sut.stale)
        XCTAssertEqual(sut.statusText, "58%?")
        XCTAssertNotNil(sut.errorMessage)
        XCTAssertEqual(client.requests.count, 0)
    }

    @MainActor
    func testRefreshCooldownUsesFiveMinutesAndDoesNotSendReset() async throws {
        let clock = FakeClock()
        let first = try snapshot(used: 50)
        let second = try snapshot(used: 60)
        let client = FakeQuotaClient(reads: [.success(first), .success(second)])
        let sut = store(client, clock: clock)
        await sut.refresh()?.value

        clock.advance(299)
        XCTAssertNil(sut.tick())
        XCTAssertEqual(client.readCount, 1)
        clock.advance(1)
        await sut.tick()?.value
        XCTAssertEqual(client.readCount, 2)
        XCTAssertEqual(sut.statusText, "40%")
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testMenuRefreshThresholdIsIndependentOfScheduledPolling() async throws {
        let clock = FakeClock()
        let client = FakeQuotaClient(reads: [.success(try snapshot()), .success(try snapshot(used: 80))])
        let sut = store(client, clock: clock)
        await sut.refresh()?.value
        clock.advance(59)
        XCTAssertNil(sut.refreshIfOlderThan(60))
        clock.advance(1)
        await sut.refreshIfOlderThan(60)?.value
        XCTAssertEqual(sut.statusText, "20%")
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testReadOnlyActionsNeverRequestAuthenticationOrRedeem() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial), .success(initial)])
        let auth = FakeResetAuthenticator()
        let sut = store(client, authentication: auth)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        XCTAssertTrue(sut.canRequestReset(credit))
        XCTAssertFalse(sut.isRetry(credit))
        sut.cancelResetAuthentication()
        await sut.refresh()?.value
        XCTAssertTrue(auth.attempts.isEmpty)
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testApprovalUsesSelectedCreditExactlyOnceAndRefreshes() async throws {
        let initial = try snapshot()
        let refreshed = try snapshot(count: 0, used: 5)
        let client = FakeQuotaClient(reads: [.success(initial), .success(refreshed)], resets: [.success(.reset)])
        let auth = FakeResetAuthenticator(nil)
        let sut = store(client, authentication: auth)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        let pending = try XCTUnwrap(sut.requestReset(credit))
        let attempt = try XCTUnwrap(auth.attempts.first)
        await attempt.waitUntilStarted()
        XCTAssertEqual(attempt.reason, "Spend one Codex reset credit on the signed-in account.")
        XCTAssertNil(sut.requestReset(credit))
        XCTAssertTrue(client.requests.isEmpty)
        attempt.finish(.approved)
        await pending.value
        XCTAssertTrue(attempt.invalidated)
        XCTAssertEqual(client.requests.count, 1)
        XCTAssertEqual(client.requests.first?.creditID, "fixture-credit")
        XCTAssertEqual(client.requests.first?.accountID, "fixture-account")
        XCTAssertFalse(sut.resetting)
        XCTAssertFalse(sut.authenticating)
        XCTAssertEqual(sut.snapshot, refreshed)
        XCTAssertEqual(sut.statusText, "95%")
        XCTAssertEqual(sut.verifiedResetRefresh, 1)
        XCTAssertEqual(sut.resetMessage, "Reset applied.")
        XCTAssertFalse(sut.resetMessageIsWarning)
    }

    @MainActor
    func testUnsuccessfulAuthenticationNeverRedeems() async throws {
        for outcome: ResetAuthenticationResult in [.cancelled, .denied, .unavailable] {
            let initial = try snapshot()
            let client = FakeQuotaClient(reads: [.success(initial)])
            let auth = FakeResetAuthenticator(outcome)
            let sut = store(client, authentication: auth)
            await sut.refresh()?.value
            let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
            await sut.requestReset(credit)?.value
            XCTAssertTrue(client.requests.isEmpty)
            XCTAssertEqual(client.readCount, 1)
            XCTAssertTrue(auth.attempts.first?.invalidated == true)
            XCTAssertFalse(sut.authenticating)
            XCTAssertFalse(sut.hasUnconfirmedReset)
            XCTAssertTrue(sut.resetMessageIsWarning)
        }
    }

    @MainActor
    func testLateApprovalAfterCancellationCannotAuthorizeAnotherAttempt() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial), .success(initial)], resets: [.success(.reset)])
        let auth = FakeResetAuthenticator(nil)
        let sut = store(client, authentication: auth)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        let old = try XCTUnwrap(sut.requestReset(credit))
        let first = try XCTUnwrap(auth.attempts.first)
        await first.waitUntilStarted()
        sut.cancelResetAuthentication()
        XCTAssertTrue(first.invalidated)
        let new = try XCTUnwrap(sut.requestReset(credit))
        let second = try XCTUnwrap(auth.attempts.last)
        await second.waitUntilStarted()
        first.finish(.approved)
        await old.value
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertTrue(sut.authenticating)
        second.finish(.approved)
        await new.value
        XCTAssertEqual(client.requests.count, 1)
        XCTAssertEqual(auth.attempts.count, 2)
    }

    @MainActor
    func testAccountSwitchAndSelectionChangesInvalidateAuthentication() async throws {
        let initial = try snapshot(expires: "1050")
        for changed in [
            Result<QuotaSnapshot, Error>.success(try snapshot(account: "other-fixture", expires: "1050")),
            .success(try snapshot(credit: "other-credit", expires: "1050")),
            .success(try snapshot(expires: "1051")),
            .failure(QuotaError.timedOut),
        ] {
            let client = FakeQuotaClient(reads: [.success(initial), changed, .success(initial)])
            let auth = FakeResetAuthenticator(nil)
            let sut = store(client, authentication: auth)
            await sut.refresh()?.value
            let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
            let pending = try XCTUnwrap(sut.requestReset(credit))
            let attempt = try XCTUnwrap(auth.attempts.first)
            await attempt.waitUntilStarted()
            await sut.refresh()?.value
            XCTAssertTrue(attempt.invalidated)
            await sut.refresh()?.value
            attempt.finish(.approved)
            await pending.value
            XCTAssertTrue(client.requests.isEmpty)
            XCTAssertFalse(sut.authenticating)
        }
    }

    @MainActor
    func testExpiredCreditCannotBeUsedAfterAuthentication() async throws {
        let clock = FakeClock()
        let initial = try snapshot(expires: "1050")
        let client = FakeQuotaClient(reads: [.success(initial)])
        let auth = FakeResetAuthenticator(nil)
        let sut = store(client, clock: clock, authentication: auth)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        let pending = try XCTUnwrap(sut.requestReset(credit))
        let attempt = try XCTUnwrap(auth.attempts.first)
        await attempt.waitUntilStarted()
        clock.advance(50)
        attempt.finish(.approved)
        await pending.value
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertFalse(sut.canRequestReset(credit))
        XCTAssertTrue(sut.resetMessageIsWarning)
    }

    @MainActor
    func testAmbiguousResetNeverRetriesAutomaticallyAndReusesKeyOnlyOnExplicitRetry() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(
            reads: [.success(initial), .success(initial), .success(try snapshot(count: 0, used: 0))],
            resets: [.failure(QuotaError.timedOut), .success(.alreadyRedeemed)]
        )
        let auth = FakeResetAuthenticator(nil)
        let sut = store(client, authentication: auth)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        for index in 0..<2 {
            let pending = try XCTUnwrap(sut.requestReset(credit))
            let attempt = auth.attempts[index]
            await attempt.waitUntilStarted()
            XCTAssertEqual(client.requests.count, index)
            attempt.finish(.approved)
            await pending.value
            XCTAssertTrue(attempt.invalidated)
        }
        XCTAssertEqual(auth.attempts.count, 2)
        XCTAssertEqual(client.requests.count, 2)
        XCTAssertEqual(client.requests.first, client.requests.last)
        XCTAssertEqual(sut.statusText, "100%")
        XCTAssertTrue(sut.resetMessageIsWarning)
        XCTAssertEqual(sut.verifiedResetRefresh, 0)
    }

    @MainActor
    func testCancellationNoticeCanBeDismissedWithoutRedeeming() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let sut = store(client, authentication: FakeResetAuthenticator(.cancelled))
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        await sut.requestReset(credit)?.value
        XCTAssertNotNil(sut.resetMessage)
        XCTAssertTrue(sut.resetMessageIsDismissible)
        sut.dismissResetMessage()
        XCTAssertNil(sut.resetMessage)
        XCTAssertFalse(sut.resetMessageIsDismissible)
        XCTAssertTrue(sut.authenticationRequired)
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testCancellationNoticeExpiresWithoutChangingAccountState() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let sut = store(
            client,
            authentication: FakeResetAuthenticator(.cancelled),
            cancellationNoticeDuration: .milliseconds(20)
        )
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        await sut.requestReset(credit)?.value
        XCTAssertNotNil(sut.resetMessage)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(sut.resetMessage)
        XCTAssertFalse(sut.resetMessageIsDismissible)
        XCTAssertEqual(sut.snapshot, initial)
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testEscapeDismissesSettingsBeforeClosingPopover() async throws {
        let sut = store(FakeQuotaClient(reads: []))
        var settingsClosed = false
        var popoverClosed = false
        QuotaPanel.handleEscape(
            model: sut, showingSettings: true,
            closeSettings: { settingsClosed = true },
            closePopover: { popoverClosed = true }
        )
        XCTAssertTrue(settingsClosed)
        XCTAssertFalse(popoverClosed)
        QuotaPanel.handleEscape(
            model: sut, showingSettings: false,
            closeSettings: { XCTFail("Settings are already closed") },
            closePopover: { popoverClosed = true }
        )
        XCTAssertTrue(popoverClosed)
    }

    @MainActor
    func testEscapeCancelsPendingResetBeforeClosingPopover() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let auth = FakeResetAuthenticator(nil)
        let sut = store(client, authentication: auth)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        let pending = try XCTUnwrap(sut.requestReset(credit))
        let attempt = try XCTUnwrap(auth.attempts.first)
        await attempt.waitUntilStarted()
        var popoverClosed = false
        QuotaPanel.handleEscape(
            model: sut, showingSettings: false,
            closeSettings: { XCTFail("Settings are closed") },
            closePopover: { popoverClosed = true }
        )
        XCTAssertFalse(popoverClosed)
        XCTAssertTrue(attempt.invalidated)
        XCTAssertFalse(sut.authenticating)
        attempt.finish(.approved)
        await pending.value
        XCTAssertTrue(client.requests.isEmpty)
        QuotaPanel.handleEscape(
            model: sut, showingSettings: false,
            closeSettings: { XCTFail("Settings are closed") },
            closePopover: { popoverClosed = true }
        )
        XCTAssertTrue(popoverClosed)
    }

    @MainActor
    func testEscapeCancelsHoldSelectionBeforeClosingPopover() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let sut = store(client, authenticationRequired: false)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        sut.requestReset(credit)
        XCTAssertNotNil(sut.resetConfirmation)
        QuotaPanel.handleEscape(
            model: sut, showingSettings: false,
            closeSettings: { XCTFail("Settings are closed") },
            closePopover: { XCTFail("A pending reset must be canceled first") }
        )
        XCTAssertNil(sut.resetConfirmation)
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testConsecutiveCancellationNoticesHaveIndependentExpiry() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let sut = store(
            client,
            authentication: FakeResetAuthenticator(.cancelled),
            cancellationNoticeDuration: .seconds(1)
        )
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        await sut.requestReset(credit)?.value
        XCTAssertTrue(sut.resetMessageIsDismissible)
        try await Task.sleep(for: .milliseconds(600))
        await sut.requestReset(credit)?.value
        XCTAssertTrue(sut.resetMessageIsDismissible)
        // The first expiry is now due, but the second notice must remain.
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNotNil(sut.resetMessage)
        XCTAssertTrue(sut.resetMessageIsDismissible)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(sut.resetMessage)
        XCTAssertFalse(sut.resetMessageIsDismissible)
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertEqual(sut.snapshot, initial)
        XCTAssertTrue(sut.authenticationRequired)
    }

    @MainActor
    func testEmptyFeedbackDoesNotAddStackSpacing() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let sut = store(client, authentication: FakeResetAuthenticator(.cancelled))
        await sut.refresh()?.value

        func height(spacing: CGFloat, includeFeedback: Bool) -> CGFloat {
            let host = NSHostingView(rootView: VStack(spacing: spacing) {
                Text("Before")
                if includeFeedback {
                    ResetFeedback(model: sut)
                }
                Text("After")
            }.frame(width: 300).fixedSize(horizontal: false, vertical: true))
            return host.fittingSize.height
        }

        for spacing: CGFloat in [10, 16] {
            XCTAssertEqual(height(spacing: spacing, includeFeedback: true),
                           height(spacing: spacing, includeFeedback: false), accuracy: 0.5)
        }

        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        await sut.requestReset(credit)?.value
        for spacing: CGFloat in [10, 16] {
            XCTAssertGreaterThan(height(spacing: spacing, includeFeedback: true),
                                 height(spacing: spacing, includeFeedback: false))
        }
        sut.dismissResetMessage()
        for spacing: CGFloat in [10, 16] {
            XCTAssertEqual(height(spacing: spacing, includeFeedback: true),
                           height(spacing: spacing, includeFeedback: false), accuracy: 0.5)
        }
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testOldCancellationTimerCannotHideAuthenticationFailure() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let auth = FakeResetAuthenticator(nil)
        let sut = store(client, authentication: auth, cancellationNoticeDuration: .milliseconds(40))
        await sut.refresh()?.value
        let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
        let first = try XCTUnwrap(sut.requestReset(credit))
        await auth.attempts[0].waitUntilStarted()
        auth.attempts[0].finish(.cancelled)
        await first.value
        let second = try XCTUnwrap(sut.requestReset(credit))
        await auth.attempts[1].waitUntilStarted()
        auth.attempts[1].finish(.denied)
        await second.value
        sut.dismissResetMessage()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(sut.resetMessage, "Device authentication failed. No changes were made.")
        XCTAssertFalse(sut.resetMessageIsDismissible)
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testNoCreditNothingToResetAndPreflightRejectionRemainWarnings() async throws {
        for result: Result<ResetOutcome, Error> in [
            .success(.noCredit), .success(.nothingToReset), .failure(QuotaError.resetNoLongerAvailable),
        ] {
            let initial = try snapshot()
            let client = FakeQuotaClient(reads: [.success(initial), .success(initial)], resets: [result])
            let sut = store(client)
            await sut.refresh()?.value
            let credit = try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)
            await sut.requestReset(credit)?.value
            let first = try XCTUnwrap(client.requests.first)
            XCTAssertTrue(sut.resetMessageIsWarning)
            XCTAssertNotNil(sut.resetMessage)
            XCTAssertEqual(client.requests, [first])
            XCTAssertFalse(sut.isRetry(credit))
        }
    }

    @MainActor
    func testTwoUnconfirmedAttemptsSurviveCancelRefreshAndAccountChanges() async throws {
        let both = try QuotaSnapshot.decode(
            Data(
                #"""
                {"result":{"accountId":"fixture","rateLimits":{"primary":{"usedPercent":25}},
                "rateLimitResetCredits":{"availableCount":2,"credits":[
                {"id":"a","status":"available","resetType":"codexRateLimits","expiresAt":null},
                {"id":"b","status":"available","resetType":"codexRateLimits","expiresAt":null}]}}}
                """#.utf8
            )
        )
        let client = FakeQuotaClient(
            reads: [
                .success(both), .success(both), .success(both), .success(try snapshot(account: "other", credit: "a")),
                .success(both), .success(both), .success(both), .success(both),
            ],
            resets: [
                .failure(QuotaError.timedOut), .failure(QuotaError.serverExited),
                .failure(QuotaError.resetNotSubmitted), .success(.alreadyRedeemed), .success(.reset),
            ]
        )
        let sut = store(client)
        await sut.refresh()?.value
        let credits = try XCTUnwrap(both.resetCredits?.visibleCredits)
        for credit in credits {
            await sut.requestReset(credit)?.value
            XCTAssertTrue(sut.isRetry(credit))
            XCTAssertTrue(sut.hasUnconfirmedReset)
        }
        await sut.refresh()?.value
        XCTAssertFalse(sut.hasUnconfirmedReset)
        XCTAssertFalse(sut.isRetry(try XCTUnwrap(sut.snapshot?.resetCredits?.visibleCredits.first)))
        await sut.refresh()?.value
        XCTAssertTrue(sut.hasUnconfirmedReset)
        XCTAssertEqual(client.requests.count, 2)
        for index in [0, 0, 1] {
            let request = client.requests[index]
            await sut.requestReset(credits[index])?.value
            XCTAssertEqual(client.requests.last, request)
            XCTAssertEqual(sut.hasUnconfirmedReset, index == 0)
        }
        XCTAssertFalse(sut.isRetry(credits[0]))
    }

    @MainActor
    func testLostSuccessResponseAndRestartNeverInferResetOrResubmit() async throws {
        let before = try snapshot()
        let after = try snapshot(count: 0, used: 0)
        let client = FakeQuotaClient(
            reads: [.success(before), .success(after), .success(after), .success(after)],
            resets: [.failure(QuotaError.serverExited)]
        )
        let sut = store(client)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(before.resetCredits?.visibleCredits.first)
        await sut.requestReset(credit)?.value
        await sut.refresh()?.value
        XCTAssertTrue(sut.hasUnconfirmedReset)
        XCTAssertNil(sut.resetMessage)
        XCTAssertFalse(sut.canRequestReset(credit))
        let restarted = store(client)
        XCTAssertNil(restarted.requestReset(credit))
        XCTAssertFalse(restarted.canRequestReset(credit))
        await restarted.refresh()?.value
        XCTAssertFalse(restarted.canRequestReset(credit))
        XCTAssertEqual(client.requests.count, 1)
    }

    @MainActor
    func testFeedbackIsScopedWhenAccountChangesAfterRedemption() async throws {
        let initial = try snapshot()
        let other = try snapshot(account: "different")
        let client = FakeQuotaClient(reads: [.success(initial), .success(other)], resets: [.success(.reset)])
        let sut = store(client)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        await sut.requestReset(credit)?.value
        XCTAssertEqual(client.requests.count, 1)
        XCTAssertNil(sut.resetMessage)
        XCTAssertFalse(sut.resetMessageIsWarning)
        XCTAssertEqual(sut.verifiedResetRefresh, 0)
    }

    @MainActor
    func testAmbiguousIdentitiesAndUnsupportedTypesKeepQuotaAndDisableRedemption() async throws {
        let quota = try QuotaSnapshot.decode(
            Data(
                #"""
                {"result":{"accountId":"fixture","rateLimits":{"primary":{"usedPercent":25}},
                "rateLimitResetCredits":{"availableCount":4,"credits":[
                {"id":"a","status":"available","resetType":"codexRateLimits","expiresAt":1},
                {"id":"a","status":"available","resetType":"codexRateLimits","expiresAt":null},
                {"id":"b","status":"available","resetType":"other","expiresAt":null},
                {"id":"c","status":"available","expiresAt":null}]}}}
                """#.utf8
            )
        )
        let client = FakeQuotaClient(reads: [.success(quota)])
        let sut = store(client)
        await sut.refresh()?.value
        XCTAssertEqual(sut.statusText, "75%")
        XCTAssertEqual(sut.snapshot?.resetCredits?.availableCount, 4)
        for credit in try XCTUnwrap(quota.resetCredits?.visibleCredits) {
            XCTAssertFalse(sut.canRequestReset(credit))
            XCTAssertNil(sut.requestReset(credit))
        }
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testResetActionsRenderAtPanelWidthInBothAppearances() async throws {
        let value = try snapshot()
        let client = FakeQuotaClient(
            reads: [.success(value), .success(value)], resets: [.failure(QuotaError.timedOut)]
        )
        let sut = store(client)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(value.resetCredits?.visibleCredits.first)
        for retry in [false, true] {
            XCTAssertEqual(sut.isRetry(credit), retry)
            for scheme in [ColorScheme.light, .dark] {
                let panel = QuotaPanel(model: sut).environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: panel)
                renderer.scale = 1
                let image = try XCTUnwrap(renderer.cgImage)
                XCTAssertEqual(image.width, 300)
                XCTAssertGreaterThan(image.height, 300)
            }
            if !retry {
                await sut.requestReset(credit)?.value
            }
        }
        XCTAssertTrue(sut.hasUnconfirmedReset)
        XCTAssertEqual(client.requests.count, 1)
    }

    @MainActor
    func testOptOutRequiresSeparateApprovalAndNeverSpendsACredit() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let auth = FakeResetAuthenticator(nil)
        var saved = [Bool]()
        let sut = store(client, authentication: auth, saveAuthenticationRequirement: { saved.append($0) })
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        for outcome in [ResetAuthenticationResult.cancelled, .unavailable, .denied, .approved] {
            XCTAssertTrue(sut.authenticationRequired)
            let pending = try XCTUnwrap(sut.requestDisableAuthentication())
            let attempt = try XCTUnwrap(auth.attempts.last)
            await attempt.waitUntilStarted()
            XCTAssertEqual(attempt.reason, "Turn off device authentication for Codex Quota reset credits.")
            XCTAssertNil(sut.requestDisableAuthentication())
            XCTAssertNil(sut.requestReset(credit))
            XCTAssertNil(sut.confirmAccessibleReset())
            XCTAssertTrue(saved.isEmpty)
            attempt.finish(outcome)
            await pending.value
            XCTAssertTrue(client.requests.isEmpty)
        }
        XCTAssertFalse(sut.authenticationRequired)
        XCTAssertEqual(saved, [false])
        sut.enableResetAuthentication()
        XCTAssertTrue(sut.authenticationRequired)
        XCTAssertEqual(saved, [false, true])
        XCTAssertEqual(auth.attempts.count, 4)
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testDisabledSettingRequiresExplicitConfirmationForUseAndRetry() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(
            reads: [.success(initial), .success(initial), .success(initial)],
            resets: [.failure(QuotaError.timedOut), .success(.alreadyRedeemed)]
        )
        let auth = FakeResetAuthenticator()
        let sut = store(client, authentication: auth, authenticationRequired: false)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        for index in 0..<2 {
            XCTAssertNil(sut.confirmAccessibleReset())
            _ = sut.requestReset(credit)
            XCTAssertEqual(sut.resetConfirmation?.isRetry, index == 1)
            XCTAssertEqual(client.requests.count, index)
            XCTAssertNil(sut.confirmAccessibleReset())
            sut.reviewAccessibleReset()
            await sut.confirmAccessibleReset()?.value
        }
        XCTAssertTrue(auth.attempts.isEmpty)
        XCTAssertEqual(client.requests.count, 2)
        XCTAssertEqual(client.requests.first, client.requests.last)
    }

    @MainActor
    func testHoldEarlyReleaseAndDismissalNeverRedeem() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let sut = store(client, authenticationRequired: false)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        _ = sut.requestReset(credit)
        let first = try XCTUnwrap(sut.beginResetHold())
        XCTAssertNil(sut.beginResetHold())
        sut.cancelResetHold()
        await first.value
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertNil(sut.resetHoldStartedAt)
        let second = try XCTUnwrap(sut.beginResetHold())
        sut.cancelResetHold()
        await second.value
        XCTAssertTrue(client.requests.isEmpty)
        let third = try XCTUnwrap(sut.beginResetHold())
        sut.cancelResetInteraction()
        await third.value
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertNil(sut.resetConfirmation)
    }

    @MainActor
    func testHoldThresholdRedeemsOnceWithoutNativeAuthentication() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial), .success(initial)], resets: [.success(.reset)])
        let auth = FakeResetAuthenticator()
        let sut = store(client, authentication: auth, authenticationRequired: false)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        _ = sut.requestReset(credit)
        let started = ContinuousClock.now
        let hold = try XCTUnwrap(sut.beginResetHold())
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertNil(sut.beginResetHold())
        await hold.value
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), QuotaStore.resetHoldDuration)
        XCTAssertEqual(client.requests.count, 1)
        XCTAssertNil(sut.beginResetHold())
        XCTAssertTrue(sut.resetHoldCompleted)
        XCTAssertTrue(auth.attempts.isEmpty)
    }

    @MainActor
    func testHoldRejectsExpiredOrChangedSelection() async throws {
        let clock = FakeClock()
        let initial = try snapshot(expires: "1050")
        let other = try snapshot(account: "other-fixture", expires: "1050")
        let client = FakeQuotaClient(reads: [.success(initial), .success(other), .success(initial)])
        let sut = store(client, clock: clock, authenticationRequired: false)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        _ = sut.requestReset(credit)
        let changed = try XCTUnwrap(sut.beginResetHold())
        await sut.refresh()?.value
        await changed.value
        XCTAssertNil(sut.resetConfirmation)
        XCTAssertTrue(client.requests.isEmpty)
        await sut.refresh()?.value
        _ = sut.requestReset(credit)
        let expired = try XCTUnwrap(sut.beginResetHold())
        clock.advance(50)
        await expired.value
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertFalse(sut.resetHoldCompleted)
        XCTAssertTrue(sut.resetMessageIsWarning)
    }

    @MainActor
    func testSettingChangesCannotAuthorizePendingResetOrOptOut() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let auth = FakeResetAuthenticator(nil)
        var saved = [Bool]()
        let sut = store(
            client, authentication: auth, authenticationRequired: false,
            saveAuthenticationRequirement: { saved.append($0) }
        )
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        _ = sut.requestReset(credit)
        XCTAssertNotNil(sut.resetConfirmation)
        let hold = try XCTUnwrap(sut.beginResetHold())
        sut.enableResetAuthentication()
        await hold.value
        XCTAssertNil(sut.resetConfirmation)
        XCTAssertNil(sut.resetHoldStartedAt)
        XCTAssertNil(sut.confirmAccessibleReset())
        XCTAssertTrue(client.requests.isEmpty)
        let first = try XCTUnwrap(sut.requestReset(credit))
        let spend = try XCTUnwrap(auth.attempts.first)
        await spend.waitUntilStarted()
        XCTAssertNil(sut.requestDisableAuthentication())
        sut.cancelResetInteraction()
        let second = try XCTUnwrap(sut.requestDisableAuthentication())
        let setting = try XCTUnwrap(auth.attempts.last)
        await setting.waitUntilStarted()
        spend.finish(.approved)
        await first.value
        XCTAssertTrue(sut.authenticationRequired)
        XCTAssertTrue(client.requests.isEmpty)
        sut.cancelResetInteraction()
        setting.finish(.approved)
        await second.value
        XCTAssertTrue(sut.authenticationRequired)
        XCTAssertEqual(saved, [true])
        XCTAssertTrue(client.requests.isEmpty)
    }

    @MainActor
    func testHoldAndAccessibleConfirmationRenderAtPopoverWidth() async throws {
        let initial = try snapshot()
        let client = FakeQuotaClient(reads: [.success(initial)])
        let sut = store(client, authenticationRequired: false)
        await sut.refresh()?.value
        let credit = try XCTUnwrap(initial.resetCredits?.visibleCredits.first)
        _ = sut.requestReset(credit)
        XCTAssertEqual(sut.resetConfirmation?.position, 1)
        for reviewing in [false, true] {
            if reviewing {
                sut.reviewAccessibleReset()
            }
            for scheme in [ColorScheme.light, .dark] {
                let panel = QuotaPanel(model: sut).environment(\.colorScheme, scheme)
                let image = try XCTUnwrap(ImageRenderer(content: panel).cgImage)
                XCTAssertEqual(image.width, 300)
                XCTAssertGreaterThan(image.height, 300)
            }
        }
        XCTAssertTrue(client.requests.isEmpty)
    }

    func testAuthenticationPreferenceDefaultsOnAndStoresOnlyExplicitBooleans() throws {
        let suite = "CodexQuotaTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = ResetAuthenticationPreference.key
        XCTAssertTrue(ResetAuthenticationPreference.isRequired(in: defaults))
        defaults.set("false", forKey: key)
        XCTAssertTrue(ResetAuthenticationPreference.isRequired(in: defaults))
        defaults.set(false, forKey: key)
        XCTAssertFalse(ResetAuthenticationPreference.isRequired(in: try XCTUnwrap(UserDefaults(suiteName: suite))))
        defaults.set(true, forKey: key)
        XCTAssertTrue(ResetAuthenticationPreference.isRequired(in: defaults))
    }

    @MainActor
    func testSettingsLayerRendersAtPopoverWidthInBothAppearances() throws {
        for required in [true, false] {
            let client = FakeQuotaClient(reads: [])
            let sut = store(client, authenticationRequired: required)
            for scheme in [ColorScheme.light, .dark] {
                let panel = ResetSettingsLayer(model: sut, isPresented: true, onClose: {}).frame(width: 284).environment(
                    \.colorScheme, scheme
                )
                let image = try XCTUnwrap(ImageRenderer(content: panel).cgImage)
                XCTAssertEqual(image.width, 284)
                XCTAssertGreaterThan(image.height, 80)
            }
            XCTAssertTrue(client.requests.isEmpty)
        }
    }

    @MainActor
    func testBlockedAccountRemainsDistinctFromStaleAndUnavailable() async throws {
        let client = FakeQuotaClient(reads: [.success(try snapshot(allowed: false))])
        let sut = store(client)
        await sut.refresh()?.value
        XCTAssertEqual(sut.displayStatus, "Included usage blocked")
        XCTAssertEqual(sut.statusText, "58%!")
        XCTAssertFalse(sut.stale)
    }
}
