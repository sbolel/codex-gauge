import Foundation
import XCTest

@testable import QuotaCore

final class QuotaEdgeCaseTests: XCTestCase {
    private func snapshot(_ fields: String) throws -> QuotaSnapshot {
        try QuotaSnapshot.decode(Data("{\"result\":{\(fields)}}".utf8))
    }

    private func credit(_ fields: String) throws -> ResetCredit {
        try JSONDecoder().decode(ResetCredit.self, from: Data("{\(fields)}".utf8))
    }

    func testPlanTypesAndWindowDurationsAreLabeled() throws {
        for (duration, expected) in [
            (300, "5-hour"), (10080, "Weekly"), (1440, "1-day"), (120, "2-hour"), (15, "15-minute"),
            (0, "Quota window"), (-5, "Quota window"),
        ] {
            let decoded = try snapshot(
                #""rateLimits":{"primary":{"usedPercent":50,"windowDurationMins":\#(duration)}} "#
            )
            XCTAssertEqual(decoded.windows.first?.label, expected, "\(duration)")
            XCTAssertEqual(decoded.windows.first?.id, expected)
        }
        for (plan, expected) in [
            ("promax", "Pro Max"), ("prolite", "Pro Lite"), ("pro", "Pro"), ("plus", "Plus"), ("free", "Free"),
            ("team_plan", "Team Plan"),
        ] {
            let decoded = try snapshot(#""rateLimits":{"secondary":{"usedPercent":9},"planType":"\#(plan)"} "#)
            XCTAssertEqual(decoded.plan, expected, plan)
            XCTAssertEqual(decoded.remainingPercent, 91)
        }
    }

    func testUnknownResetDatesAndMalformedQuotaAreNotFabricated() throws {
        for timestamp in ["0", "-1", "null"] {
            let decoded = try snapshot(#""rateLimits":{"primary":{"usedPercent":0,"resetsAt":\#(timestamp)}} "#)
            XCTAssertEqual(decoded.remainingPercent, 100)
            XCTAssertNil(decoded.windows.first?.resetsAt)
        }
        for data in [
            "garbage", #"{"result":{"rateLimits":{"primary":{"usedPercent":"50"}}}}"#,
            #"{"result":{"rateLimits":{"primary":{"usedPercent":1,"resetsAt":"tomorrow"}}}}"#,
        ] {
            XCTAssertThrowsError(try QuotaSnapshot.decode(Data(data.utf8))) {
                XCTAssertEqual($0 as? QuotaError, .invalidResponse)
            }
        }
    }

    func testExplicitCodexLegacyBucketAndUnknownIdentity() throws {
        let decoded = try snapshot(#""rateLimits":{"limitId":"codex","primary":{"usedPercent":15}},"accountId":123"#)
        XCTAssertEqual(decoded.remainingPercent, 85)
        XCTAssertNil(decoded.accountID)
        XCTAssertNil(decoded.plan)
        XCTAssertNil(decoded.ordinaryUsageAllowed)
    }

    func testStalenessBoundaryAndBlockedIndicatorPriority() throws {
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertFalse(QuotaPresentation.isStale(retrievedAt: now, now: now, failed: false))
        XCTAssertFalse(QuotaPresentation.isStale(retrievedAt: now.addingTimeInterval(-600), now: now, failed: false))
        XCTAssertTrue(QuotaPresentation.isStale(retrievedAt: now.addingTimeInterval(-600.001), now: now, failed: false))
        let blocked = try snapshot(#""ordinaryUsageAllowed":false,"rateLimits":{"primary":{"usedPercent":63}}"#)
        XCTAssertEqual(QuotaPresentation.statusText(snapshot: blocked, stale: false), "37%!")
        XCTAssertEqual(QuotaPresentation.compactStatusText(snapshot: blocked, stale: true), "37?")
        let noStatus = try snapshot(#""rateLimits":{"primary":{"usedPercent":30}}"#)
        XCTAssertEqual(QuotaPresentation.statusText(snapshot: noStatus, stale: false), "70%")
    }

    func testUnknownOrMalformedCreditIdentityAndExpirationAreNotRedeemable() throws {
        let now = Date(timeIntervalSince1970: 1000)
        for invalid in [
            #""resetType":"codexRateLimits","status":"available","expiresAt":null"#,
            #""id":"","resetType":"codexRateLimits","status":"available","expiresAt":null"#,
            #""id":2,"resetType":"codexRateLimits","status":"available","expiresAt":null"#,
            #""id":"credit-a","expiresAt":null"#,
            #""id":"credit-a","resetType":"codexRateLimits","status":"redeemed","expiresAt":null"#,
            #""id":"credit-a","resetType":"codexRateLimits","status":"available""#,
            #""id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":"tomorrow""#,
            #""id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":-1"#,
            #""id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":1000"#,
        ] {
            XCTAssertFalse(try credit(invalid).isRedeemable(at: now), invalid)
        }
        XCTAssertTrue(
            try credit(#""id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":1001"#)
                .isRedeemable(at: now)
        )
        XCTAssertTrue(
            try credit(#""id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":null"#)
                .isRedeemable(at: now)
        )
    }

    func testCreditTitleDefaultsAndExpirationPresentation() throws {
        XCTAssertEqual(try credit(#""title":"A\nB\u001bC""#).title, "ABC")
        XCTAssertEqual(QuotaPresentation.safeLabel(String(repeating: "Q", count: 300)).count, 96)
        for fields in [#""title":"" "#, #""title":"  " "#, #""title":2 "#] {
            XCTAssertEqual(try credit(fields).title, "Reset credit")
        }
        XCTAssertEqual(try credit(#""title":"  Full reset  ""#).title, "Full reset")
        XCTAssertEqual(ResetCreditExpiration.never.text, "No expiration")
        XCTAssertEqual(ResetCreditExpiration.unknown.text, "Expiration not reported")
        XCTAssertTrue(ResetCreditExpiration.expires(Date(timeIntervalSince1970: 1000)).text.hasPrefix("Expires "))
    }

    func testCreditCountdownUsesSharedDeadlineAndDoesNotImplyAvailabilityAfterExpiry() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let later = now.addingTimeInterval(3660)
        let countdown = try XCTUnwrap(QuotaPresentation.countdownText(until: later, from: now))
        XCTAssertTrue(countdown.hasSuffix(" · \(later.formatted(date: .abbreviated, time: .shortened))"))
        XCTAssertEqual(ResetCreditExpiration.expires(later).countdownText(at: now), "Expires in \(countdown)")
        let soon = now.addingTimeInterval(30)
        XCTAssertTrue(ResetCreditExpiration.expires(soon).countdownText(at: now).hasPrefix("Expires in <1m · "))
        XCTAssertNil(QuotaPresentation.countdownText(until: now, from: now))
        XCTAssertEqual(ResetCreditExpiration.expires(now).countdownText(at: now), "Expiration passed · awaiting refresh")
        XCTAssertEqual(ResetCreditExpiration.expires(later).countdownText(at: later.addingTimeInterval(1)),
                       "Expiration passed · awaiting refresh")
        XCTAssertEqual(ResetCreditExpiration.never.countdownText(at: now), "No expiration")
        XCTAssertEqual(ResetCreditExpiration.unknown.countdownText(at: now), "Expiration not reported")
    }

    func testRedeemRequestRequiresExactNonemptyAccountCreditAndKey() throws {
        let decoded = try snapshot(
            #""accountId":"account-a","rateLimits":{"primary":{"usedPercent":42}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":null},{"id":"credit-b","resetType":"codexRateLimits","status":"available","expiresAt":null}]}"#
        )
        let now = Date(timeIntervalSince1970: 1000)
        for request in [
            ResetRequest(accountID: "", creditID: "credit-a"),
            ResetRequest(accountID: "other", creditID: "credit-a"),
            ResetRequest(accountID: "account-a", creditID: ""),
            ResetRequest(accountID: "account-a", creditID: "credit-b"),
            ResetRequest(accountID: "account-a", creditID: "credit-a", idempotencyKey: ""),
        ] {
            XCTAssertFalse(decoded.canRedeem(request, at: now))
        }
        let request = ResetRequest(accountID: "account-a", creditID: "credit-a")
        XCTAssertTrue(decoded.canRedeem(request, at: now))
        XCTAssertNotEqual(
            request.idempotencyKey, ResetRequest(accountID: "account-a", creditID: "credit-a").idempotencyKey
        )
    }

    func testMalformedCreditDetailsPreserveAuthoritativeCount() throws {
        let decoded = try snapshot(
            #""rateLimits":{"primary":{"usedPercent":42}},"rateLimitResetCredits":{"availableCount":3,"credits":"malformed"}"#
        )
        XCTAssertEqual(decoded.resetCredits?.availableCount, 3)
        XCTAssertEqual(decoded.resetCredits?.visibleCredits, [])
        XCTAssertEqual(decoded.resetCredits?.missingDetailCount, 3)
        XCTAssertEqual(decoded.remainingPercent, 58)
    }

    func testUnreadableBadgeStillHasVisibleGaugeAndWidth() {
        let badge = BadgeTypography(text: "—")
        XCTAssertGreaterThan(badge.textWidth, 0)
        XCTAssertGreaterThan(badge.gaugeRadius, 0)
        XCTAssertGreaterThan(badge.itemWidth, QuotaPresentation.gaugeWidth)
        XCTAssertLessThanOrEqual(
            badge.gaugeCenter.y + badge.gaugeRadius + BadgeTypography.strokeWidth / 2, BadgeTypography.height
        )
    }
}
