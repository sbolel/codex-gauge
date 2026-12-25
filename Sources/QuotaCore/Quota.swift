import Foundation

public enum QuotaError: LocalizedError, Equatable {
    case resetNotSubmitted
    case noQuota, invalidResponse, cliNotFound, timedOut, serverExited, serverRejected, resetNoLongerAvailable
    public var errorDescription: String? {
        switch self {
        case .noQuota:
            return "Codex did not report a quota window."
        case .invalidResponse:
            return "Codex returned an unexpected quota response."
        case .cliNotFound:
            return "Codex CLI not found. Install or update Codex CLI."
        case .timedOut:
            return "Codex did not respond in time."
        case .serverExited:
            return "Codex CLI exited before responding."
        case .serverRejected:
            return "Codex could not read quota. Check your Codex sign-in."
        case .resetNoLongerAvailable:
            return "The selected reset or account changed. No reset was submitted."
        case .resetNotSubmitted:
            return "Could not complete the reset checks. No reset was submitted."
        }
    }
}

public struct QuotaWindow: Decodable, Equatable, Sendable, Identifiable {
    public let usedPercent: Int
    public let windowDurationMins: Int?
    public let resetsAt: Date?
    public let label: String
    public var remainingPercent: Int {
        max(0, 100 - min(100, usedPercent))
    }

    public var id: String {
        label
    }

    private enum CodingKeys: String, CodingKey { case usedPercent, windowDurationMins, resetsAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        usedPercent = try c.decode(Int.self, forKey: .usedPercent)
        guard usedPercent >= 0 else {
            throw QuotaError.invalidResponse
        }
        windowDurationMins = try c.decodeIfPresent(Int.self, forKey: .windowDurationMins)
        let epoch = try c.decodeIfPresent(Int64.self, forKey: .resetsAt)
        resetsAt = epoch.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
        label = Self.label(for: windowDurationMins)
    }

    private static func label(for duration: Int?) -> String {
        guard let duration, duration > 0 else {
            return "Quota window"
        }
        switch duration {
        case 300:
            return "5-hour"
        case 10080:
            return "Weekly"
        default:
            if duration % 1440 == 0 {
                return "\(duration / 1440)-day"
            }
            if duration % 60 == 0 {
                return "\(duration / 60)-hour"
            }
            return "\(duration)-minute"
        }
    }
}

public struct QuotaSnapshot: Equatable, Sendable {
    public let windows: [QuotaWindow]
    public let plan: String?
    public let ordinaryUsageAllowed: Bool?
    public let resetCredits: ResetCreditSummary?
    public let accountID: String?
    public func canRedeem(_ request: ResetRequest, at now: Date) -> Bool {
        guard ResetRequest.validIdentifier(request.accountID), ResetRequest.validIdentifier(request.idempotencyKey),
              accountID == request.accountID, let credit = resetCredits?.uniqueCredit(id: request.creditID),
              credit.expiration == request.expiration
        else {
            return false
        }
        return credit.isRedeemable(at: now)
    }

    public var remainingPercent: Int {
        windows.map(\.remainingPercent).min() ?? 0
    }

    private struct Envelope: Decodable { let result: Result? }
    private struct Result: Decodable {
        let rateLimits: Bucket
        let rateLimitsByLimitId: [String: Bucket]?
        let ordinaryUsageAllowed: Bool?
        let rateLimitResetCredits: ResetCreditSummary?
        let accountId: String?
        private enum CodingKeys: String, CodingKey {
            case rateLimits, rateLimitsByLimitId, ordinaryUsageAllowed, rateLimitResetCredits, accountId
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            rateLimits = try c.decode(Bucket.self, forKey: .rateLimits)
            rateLimitsByLimitId = try c.decodeIfPresent([String: Bucket].self, forKey: .rateLimitsByLimitId)
            ordinaryUsageAllowed = try c.decodeIfPresent(Bool.self, forKey: .ordinaryUsageAllowed)
            accountId = try? c.decodeIfPresent(String.self, forKey: .accountId)
            // A malformed optional reset summary must not break the primary quota display.
            rateLimitResetCredits = try? c.decodeIfPresent(ResetCreditSummary.self, forKey: .rateLimitResetCredits)
        }
    }

    private struct Bucket: Decodable {
        let limitId: String?
        let primary: QuotaWindow?
        let secondary: QuotaWindow?
        let planType: String?
    }

    public static func decode(_ data: Data) throws -> Self {
        let envelope: Envelope
        do { envelope = try JSONDecoder().decode(Envelope.self, from: data) } catch let error as QuotaError {
            throw error
        } catch { throw QuotaError.invalidResponse }
        guard let result = envelope.result else {
            throw QuotaError.serverRejected
        }
        let bucket: Bucket
        if let codex = result.rateLimitsByLimitId?["codex"] {
            bucket = codex
        } else if result.rateLimits.limitId == nil || result.rateLimits.limitId == "codex" {
            bucket = result.rateLimits
        } else {
            throw QuotaError.noQuota
        }
        let windows = [bucket.primary, bucket.secondary].compactMap { $0 }
        guard !windows.isEmpty else {
            throw QuotaError.noQuota
        }
        let plan = bucket.planType.map { value in
            switch value {
            case "promax":
                return "Pro Max"
            case "prolite":
                return "Pro Lite"
            case "pro":
                return "Pro"
            case "plus":
                return "Plus"
            case "free":
                return "Free"
            default:
                return QuotaPresentation.safeLabel(value).replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
        return Self(
            windows: windows, plan: plan, ordinaryUsageAllowed: result.ordinaryUsageAllowed,
            resetCredits: result.rateLimitResetCredits, accountID: result.accountId
        )
    }
}

public enum QuotaPresentation {
    /// Both menu text and terminal diagnostics receive these account-provided labels.
    static func safeLabel(_ value: String) -> String {
        let scalars = value.unicodeScalars.prefix(96).filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    /// Shared relative and absolute deadline formatting for account-reported windows and credits.
    public static func countdownText(until deadline: Date, from now: Date) -> String? {
        let remaining = deadline.timeIntervalSince(now)
        guard remaining > 0 else {
            return nil
        }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 2
        formatter.unitsStyle = .abbreviated
        let time = remaining < 60 ? "<1m" : formatter.string(from: remaining) ?? "<1m"
        return "\(time) · \(deadline.formatted(date: .abbreviated, time: .shortened))"
    }

    public static func isStale(retrievedAt: Date, now: Date, failed: Bool) -> Bool {
        failed || now.timeIntervalSince(retrievedAt) > 600
    }

    public static func statusText(snapshot: QuotaSnapshot?, stale: Bool) -> String {
        guard let snapshot else {
            return "—"
        }
        let suffix = stale ? "?" : (snapshot.ordinaryUsageAllowed == false ? "!" : "")
        return "\(snapshot.remainingPercent)%\(suffix)"
    }

    public static func compactStatusText(snapshot: QuotaSnapshot?, stale: Bool) -> String {
        statusText(snapshot: snapshot, stale: stale).replacingOccurrences(of: "%", with: "")
    }

    public static let gaugeWidth: CGFloat = 13
    public static let badgeGap: CGFloat = 2
    public static let outerPadding: CGFloat = 0
    public static func compactItemWidth(textWidth: CGFloat) -> CGFloat {
        gaugeWidth + badgeGap + ceil(textWidth) + outerPadding
    }

}
