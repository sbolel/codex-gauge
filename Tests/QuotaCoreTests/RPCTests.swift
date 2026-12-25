import XCTest

@testable import QuotaCore

final class RPCTests: XCTestCase {
    private func run(_ script: String, timeout: TimeInterval = 3) throws -> QuotaSnapshot {
        try QuotaRPCClient(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: timeout)
            .readQuota()
    }

    private func redeem(_ script: String, request: ResetRequest) throws -> ResetOutcome {
        try QuotaRPCClient(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: 3)
            .redeem(request)
    }

    private let approved = ResetRequest(
        accountID: "account-a", creditID: "credit-a", idempotencyKey: "logical-attempt-a"
    )
    private func resetServer(
        account: String = "account-a", credit: String = "credit-a", expires: String = "null", outcome: String = "reset"
    ) -> String {
        #"""
        IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
        IFS= read -r ready; IFS= read -r quota
        case "$quota" in *'"method":"account/rateLimits/read"'*) ;; *) exit 6;; esac
        printf '%s\n' '{"id":2,"result":{"accountId":"\#(account)","rateLimits":{"primary":{"usedPercent":68}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"\#(credit)","resetType":"codexRateLimits","status":"available","expiresAt":\#(expires)}]}}}'
        IFS= read -r consume || exit 7
        case "$consume" in *'"method":"account/rateLimitResetCredit/consume"'*) ;; *) exit 8;; esac
        case "$consume" in *'"creditId":"credit-a"'*) ;; *) exit 9;; esac
        case "$consume" in *'"idempotencyKey":"logical-attempt-a"'*) ;; *) exit 10;; esac
        printf '%s\n' '{"id":3,"result":{"outcome":"\#(outcome)"}}'
        """#
    }

    func testResetUsesExactCreditAndIdempotencyKeyAfterFreshRead() throws {
        XCTAssertEqual(try redeem(resetServer(), request: approved), .reset)
        XCTAssertEqual(try redeem(resetServer(outcome: "alreadyRedeemed"), request: approved), .alreadyRedeemed)
        XCTAssertEqual(try redeem(resetServer(outcome: "nothingToReset"), request: approved), .nothingToReset)
    }

    func testResetFailsClosedWhenAccountCreditOrExpiryChanged() throws {
        for script in [
            resetServer(account: "account-b"), resetServer(credit: "credit-b"), resetServer(expires: "1"),
            resetServer(expires: "4102444800"),
            resetServer().replacingOccurrences(of: "codexRateLimits", with: "unknown"),
        ] {
            XCTAssertThrowsError(try redeem(script, request: approved)) { error in
                XCTAssertEqual(error as? QuotaError, .resetNoLongerAvailable)
            }
        }
    }

    func testUnknownResetOutcomeIsNotSuccess() throws {
        XCTAssertThrowsError(try redeem(resetServer(outcome: "unknown"), request: approved))
    }

    func testReadsOnlyQuotaAfterHandshakeDespiteNotifications() throws {
        let quota = try run(
            #"""
            IFS= read -r init || exit 1
            case "$init" in *'"method":"initialize"'*) ;; *) exit 2;; esac
            printf '%s\n' '{"id":1,"result":{}}'
            IFS= read -r ready || exit 3
            case "$ready" in *'"method":"initialized"'*) ;; *) exit 4;; esac
            IFS= read -r quota || exit 5
            case "$quota" in *'"method":"account/rateLimits/read"'*) ;; *) exit 6;; esac
            printf '%s\n' '{"method":"account/rateLimits/updated","params":{}}'
            printf '%s' '{"id":2,"result":{"rateLimits":{"primary":'
            printf '%s\n' '{"usedPercent":45,"windowDurationMins":10080}}}}'
            """#
        )
        XCTAssertEqual(quota.remainingPercent, 55)
    }

    func testTimeoutTerminatesOwnedProcess() throws {
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try run("IFS= read -r init; while :; do :; done", timeout: 0.15)) { error in
            XCTAssertEqual(error as? QuotaError, .timedOut)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
    }

    func testEarlyExitAndServerRejectionAreNotQuota() throws {
        XCTAssertThrowsError(try run("exit 1"))
        XCTAssertThrowsError(
            try run(
                #"""
                IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
                IFS= read -r ready; IFS= read -r quota
                printf '%s\n' '{"id":2,"error":{"code":-1,"message":"test error"}}'
                """#
            )
        ) { error in
            XCTAssertEqual(error as? QuotaError, .serverRejected)
        }
    }
}
