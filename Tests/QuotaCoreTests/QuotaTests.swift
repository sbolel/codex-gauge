import XCTest

@testable import QuotaCore

final class QuotaTests: XCTestCase {
    private func decode(_ json: String) throws -> QuotaSnapshot {
        try QuotaSnapshot.decode(Data(json.utf8))
    }

    func testCompactBadgeUsesNumberWithoutOuterPadding() throws {
        let quota = try decode(#"{"result":{"rateLimits":{"primary":{"usedPercent":65}}}}"#)
        XCTAssertEqual(QuotaPresentation.compactStatusText(snapshot: quota, stale: false), "35")
        XCTAssertEqual(QuotaPresentation.compactStatusText(snapshot: quota, stale: true), "35?")
        XCTAssertEqual(QuotaPresentation.compactStatusText(snapshot: nil, stale: true), "—")
        XCTAssertEqual(QuotaPresentation.compactItemWidth(textWidth: 15), 30)
        XCTAssertEqual(QuotaPresentation.compactItemWidth(textWidth: 15.2), 31)
    }

    func testLargeBadgeDigitsAndGaugeHaveSameVisibleTop() {
        for text in ["34", "100", "0", "35?", "35!"] {
            let metrics = BadgeTypography(text: text)
            XCTAssertEqual(metrics.font.pointSize, 16)
            XCTAssertGreaterThan(metrics.digitBounds.height, 10)
            XCTAssertEqual(
                metrics.gaugeCenter.y + metrics.gaugeRadius + BadgeTypography.strokeWidth / 2,
                metrics.baselineY + metrics.digitBounds.maxY, accuracy: 0.001
            )
            XCTAssertLessThanOrEqual(
                metrics.gaugeRadius * 2 + BadgeTypography.strokeWidth, QuotaPresentation.gaugeWidth
            )
        }
    }

    // Fixed, invented timestamps below are synthetic fixtures, not real account data.
    func testResetCreditCountAndExpirationAreIndependentOfWeeklyReset() throws {
        let snapshot = try decode(
            #"{"result":{"rateLimits":{"primary":{"usedPercent":42,"resetsAt":2000007200}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"abc","title":"Full reset","status":"available","resetType":"codexRateLimits","expiresAt":2000003600,"grantedAt":2000000000}]}}}"#
        )
        let summary = try XCTUnwrap(snapshot.resetCredits)
        XCTAssertEqual(summary.availableCount, 1)
        XCTAssertEqual(summary.visibleCredits.count, 1)
        XCTAssertEqual(summary.visibleCredits[0].title, "Full reset")
        XCTAssertEqual(summary.visibleCredits[0].expiration, .expires(Date(timeIntervalSince1970: 2_000_003_600)))
        XCTAssertNotEqual(snapshot.windows[0].resetsAt, Date(timeIntervalSince1970: 2_000_003_600))
    }

    func testResetCreditSummaryDistinguishesPartialUnknownAndZero() throws {
        let partial = try decode(
            #"{"result":{"rateLimits":{"primary":{"usedPercent":33}},"rateLimitResetCredits":{"availableCount":3,"credits":[{"id":"a","status":"available","expiresAt":null},{"id":"b","status":"available"},{"id":"c","status":"redeemed","expiresAt":2000003600}]}}}"#
        )
        let summary = try XCTUnwrap(partial.resetCredits)
        XCTAssertEqual(summary.availableCount, 3)
        XCTAssertEqual(summary.visibleCredits.count, 2)
        XCTAssertEqual(summary.visibleCredits[0].expiration, .never)
        XCTAssertEqual(summary.visibleCredits[1].expiration, .unknown)
        XCTAssertEqual(summary.missingDetailCount, 1)
        let missing = try decode(
            #"{"result":{"rateLimits":{"primary":{"usedPercent":33}},"rateLimitResetCredits":{"availableCount":2,"credits":null}}}"#
        )
        XCTAssertEqual(missing.resetCredits?.missingDetailCount, 2)
        let zero = try decode(
            #"{"result":{"rateLimits":{"primary":{"usedPercent":33}},"rateLimitResetCredits":{"availableCount":0,"credits":[]}}}"#
        )
        XCTAssertEqual(zero.resetCredits?.availableCount, 0)
        XCTAssertNil(try decode(#"{"result":{"rateLimits":{"primary":{"usedPercent":33}}}}"#).resetCredits)
        XCTAssertNil(
            try decode(
                #"{"result":{"rateLimits":{"primary":{"usedPercent":33}},"rateLimitResetCredits":{"availableCount":-1}}}"#
            ).resetCredits
        )
    }

    func testWeeklyOnly() throws {
        let quota = try decode(
            #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":65,"windowDurationMins":10080,"resetsAt":2000007200},"planType":"promax"},"ordinaryUsageAllowed":true}}"#
        )
        XCTAssertEqual(quota.windows.count, 1)
        XCTAssertEqual(quota.windows[0].label, "Weekly")
        XCTAssertEqual(quota.remainingPercent, 35)
        XCTAssertEqual(quota.windows[0].resetsAt, Date(timeIntervalSince1970: 2_000_007_200))
        XCTAssertEqual(quota.plan, "Pro Max")
        XCTAssertEqual(quota.ordinaryUsageAllowed, true)
    }

    func testPrefersCodexBucketAndTightestWindow() throws {
        let quota = try decode(
            #"{"result":{"rateLimits":{"primary":{"usedPercent":99}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":10,"windowDurationMins":300},"secondary":{"usedPercent":80,"windowDurationMins":10080}},"other":{"primary":{"usedPercent":100}}}}}"#
        )
        XCTAssertEqual(quota.windows.map(\.label), ["5-hour", "Weekly"])
        XCTAssertEqual(quota.remainingPercent, 20)
    }

    func testInvalidOrMissingWindowsDoNotPretendUsageIsAvailable() throws {
        XCTAssertThrowsError(try decode(#"{"result":{"rateLimits":{"primary":{"usedPercent":-1}}}}"#))
        XCTAssertThrowsError(try decode(#"{"result":{"rateLimits":{}}}"#))
        XCTAssertThrowsError(try decode(#"{"error":{"code":-1,"message":"denied"}}"#))
        XCTAssertThrowsError(try decode(#"{"result":{"rateLimits":{"limitId":"other","primary":{"usedPercent":20}}}}"#))
    }

    func testOverageAndBackendBlock() throws {
        let quota = try decode(
            #"{"result":{"rateLimits":{"primary":{"usedPercent":120}},"ordinaryUsageAllowed":false}}"#
        )
        XCTAssertEqual(quota.remainingPercent, 0)
        XCTAssertEqual(quota.ordinaryUsageAllowed, false)
    }

    func testFreshnessDoesNotAssumeReset() throws {
        let quota = try decode(#"{"result":{"rateLimits":{"primary":{"usedPercent":65,"resetsAt":3}}}}"#)
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(QuotaPresentation.isStale(retrievedAt: now.addingTimeInterval(-601), now: now, failed: false))
        XCTAssertTrue(QuotaPresentation.isStale(retrievedAt: now, now: now, failed: true))
        XCTAssertEqual(QuotaPresentation.statusText(snapshot: quota, stale: true), "35%?")
        XCTAssertEqual(QuotaPresentation.statusText(snapshot: nil, stale: true), "—")
    }
}
