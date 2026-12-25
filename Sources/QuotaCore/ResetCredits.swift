import Foundation

public enum ResetCreditExpiration: Equatable, Sendable {
    case expires(Date)
    case never
    case unknown

    public func countdownText(at now: Date) -> String {
        switch self {
        case .expires(let date):
            guard let countdown = QuotaPresentation.countdownText(until: date, from: now) else {
                return "Expiration passed · awaiting refresh"
            }
            return "Expires in \(countdown)"
        case .never, .unknown:
            return text
        }
    }

    public var text: String {
        switch self {
        case .expires(let date):
            return "Expires \(date.formatted(date: .abbreviated, time: .shortened))"
        case .never:
            return "No expiration"
        case .unknown:
            return "Expiration not reported"
        }
    }
}

public struct ResetCredit: Decodable, Equatable, Sendable {
    public let id: String?
    public let title: String
    public let expiration: ResetCreditExpiration
    fileprivate let status: String?
    private let resetType: String?

    private enum CodingKeys: String, CodingKey { case id, title, status, expiresAt, resetType }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        let name = (try? c.decodeIfPresent(String.self, forKey: .title)).map(QuotaPresentation.safeLabel)
        title = name.flatMap { $0.isEmpty ? nil : $0 } ?? "Reset credit"
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        resetType = try? c.decodeIfPresent(String.self, forKey: .resetType)
        if !c.contains(.expiresAt) {
            expiration = .unknown
        } else if (try? c.decodeNil(forKey: .expiresAt)) == true {
            expiration = .never
        } else if let epoch = try? c.decode(Int64.self, forKey: .expiresAt), epoch > 0 {
            expiration = .expires(Date(timeIntervalSince1970: TimeInterval(epoch)))
        } else {
            expiration = .unknown
        }
    }

    public func isRedeemable(at now: Date) -> Bool {
        guard status == "available", resetType == "codexRateLimits", let id,
              ResetRequest.validIdentifier(id)
        else {
            return false
        }
        switch expiration {
        case .expires(let date):
            return date > now
        case .never:
            return true
        case .unknown:
            return false
        }
    }
}

public struct ResetCreditSummary: Decodable, Equatable, Sendable {
    /// Authoritative account-reported count, not inferred from a possibly capped detail list.
    public let availableCount: Int
    public let visibleCredits: [ResetCredit]
    private let uniqueCredits: [String: ResetCredit]
    public func uniqueCredit(id: String) -> ResetCredit? {
        uniqueCredits[id]
    }

    public var missingDetailCount: Int {
        max(0, availableCount - visibleCredits.count)
    }

    private enum CodingKeys: String, CodingKey { case availableCount, credits }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        availableCount = try c.decode(Int.self, forKey: .availableCount)
        guard availableCount >= 0 else {
            throw QuotaError.invalidResponse
        }
        let credits = (try? c.decode([ResetCredit].self, forKey: .credits)) ?? []
        visibleCredits = Array(credits.lazy.filter { $0.status == "available" }.prefix(availableCount))
        // Even a duplicate outside the visible prefix makes the identity ambiguous.
        var seen = Set<String>()
        var duplicates = Set<String>()
        for id in credits.compactMap(\.id) where !seen.insert(id).inserted {
            duplicates.insert(id)
        }
        var unique = [String: ResetCredit]()
        for credit in visibleCredits {
            if let id = credit.id, !duplicates.contains(id) {
                unique[id] = credit
            }
        }
        uniqueCredits = unique
    }
}

/// One deliberately confirmed redemption. The same key is reused after an ambiguous attempt.
public struct ResetRequest: Equatable, Sendable {
    public let accountID: String
    public let creditID: String
    public let idempotencyKey: String
    public let expiration: ResetCreditExpiration
    public init(
        accountID: String, creditID: String, expiration: ResetCreditExpiration = .never,
        idempotencyKey: String = UUID().uuidString
    ) {
        self.accountID = accountID
        self.creditID = creditID
        self.expiration = expiration
        self.idempotencyKey = idempotencyKey
    }

    static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1024 && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

public enum ResetOutcome: String, Decodable, Equatable, Sendable {
    case reset, nothingToReset, noCredit, alreadyRedeemed
    static func decode(_ data: Data) throws -> Self {
        struct Result: Decodable { let outcome: ResetOutcome }
        struct Envelope: Decodable { let result: Result }
        do { return try JSONDecoder().decode(Envelope.self, from: data).result.outcome } catch {
            throw QuotaError.invalidResponse
        }
    }
}
