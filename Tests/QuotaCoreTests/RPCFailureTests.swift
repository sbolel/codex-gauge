import Foundation
import XCTest

@testable import QuotaCore

final class RPCFailureTests: XCTestCase {
    func testWriteDeadlineWhenPipeIsNotDrainedAndFrameSizeLimit() throws {
        let pipe = Pipe()
        let start = ProcessInfo.processInfo.systemUptime
        let io = try RPCIO(
            reader: pipe.fileHandleForReading.fileDescriptor,
            writer: pipe.fileHandleForWriting.fileDescriptor, deadline: start + 0.15
        )
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        var startedWrites = 0
        XCTAssertThrowsError(try io.write(Data(repeating: 0, count: 8193)) { startedWrites += 1 }) {
            XCTAssertEqual($0 as? QuotaError, .invalidResponse)
        }
        XCTAssertEqual(startedWrites, 0)
        try io.write(Data([1])) { startedWrites += 1 }
        XCTAssertEqual(startedWrites, 1)
        func fillPipe() throws {
            let frame = Data(repeating: 0, count: 8192)
            for _ in 0..<512 {
                try io.write(frame)
            }
        }
        XCTAssertThrowsError(try fillPipe()) {
            XCTAssertEqual($0 as? QuotaError, .timedOut)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testOwnedServerIgnoringTerminationHasBoundedCleanup() {
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(
            try client("trap '' TERM; IFS= read -r init; while :; do :; done", timeout: 0.3).readQuota()
        ) {
            XCTAssertEqual($0 as? QuotaError, .timedOut)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testByteBudgetIsSharedAcrossResponses() {
        let server = client(
            #"""
            IFS= read -r init
            /usr/bin/awk 'BEGIN { printf "{\"id\":1,\"result\":\""; for(i=0;i<540000;i++) printf "a"; print "\"}" }'
            IFS= read -r ready; IFS= read -r quota
            /usr/bin/awk 'BEGIN { printf "{\"id\":2,\"result\":{\"rateLimits\":{\"primary\":{\"usedPercent\":0}},\"padding\":\""; for(i=0;i<540000;i++) printf "b"; print "\"}}" }'
            """#, timeout: 5
        )
        XCTAssertThrowsError(try server.readQuota()) { XCTAssertEqual($0 as? QuotaError, .invalidResponse) }
    }

    private func client(_ script: String, timeout: TimeInterval = 3) -> QuotaRPCClient {
        QuotaRPCClient(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: timeout)
    }

    func testIgnoresMalformedAndUnrelatedLinesThenDecodesMatchingResponse() throws {
        let snapshot = try client(
            #"""
            IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
            IFS= read -r ready; IFS= read -r quota
            printf '%s\n' 'not-json' '{"id":99,"result":{}}' '{"method":"notification","params":{}}' '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":70}}}}'
            """#
        ).readQuota()
        XCTAssertEqual(snapshot.remainingPercent, 30)
    }

    func testMatchingResponseWithoutResultFailsClosed() {
        XCTAssertThrowsError(
            try client(
                #"""
                IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
                IFS= read -r ready; IFS= read -r quota
                printf '%s\n' '{"id":2}'
                """#
            ).readQuota()
        ) {
            XCTAssertEqual($0 as? QuotaError, .invalidResponse)
        }
    }

    func testOverLimitResponseIsRejected() {
        XCTAssertThrowsError(
            try client(
                #"""
                IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
                IFS= read -r ready; IFS= read -r quota
                /usr/bin/awk 'BEGIN { for(i=0;i<1050000;i++) printf "x" }'
                """#, timeout: 5
            ).readQuota()
        ) {
            XCTAssertEqual($0 as? QuotaError, .invalidResponse)
        }
    }

    func testNonexistentExecutableFailsWithoutUsingAnotherProcess() {
        let fakeURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nonexistent = QuotaRPCClient(executableURL: fakeURL, arguments: [], timeout: 1)
        XCTAssertThrowsError(try nonexistent.readQuota()) {
            XCTAssertEqual($0 as? QuotaError, .serverExited)
        }
    }

    func testAmbiguousConsumeTimesOutWithoutAutoRetry() throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: record) }
        let script = #"""
        IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
        IFS= read -r ready; IFS= read -r quota
        printf '%s\n' '{"id":2,"result":{"accountId":"account-a","rateLimits":{"primary":{"usedPercent":65}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":null}]}}}'
        while IFS= read -r line; do printf '%s\n' "$line" >> "$1"; done
        """#
        let rpc = QuotaRPCClient(
            executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script, "fake-server", record.path],
            timeout: 1
        )
        let request = ResetRequest(accountID: "account-a", creditID: "credit-a", idempotencyKey: "fixture-key")
        XCTAssertThrowsError(try rpc.redeem(request)) {
            XCTAssertEqual($0 as? QuotaError, .timedOut)
        }
        let messages = try String(contentsOf: record, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(messages.count, 1)
        let attempted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(messages[0].utf8)) as? [String: Any])
        XCTAssertEqual(attempted["method"] as? String, "account/rateLimitResetCredit/consume")
        let params = try XCTUnwrap(attempted["params"] as? [String: String])
        XCTAssertEqual(params["idempotencyKey"], "fixture-key")
        XCTAssertEqual(params["creditId"], "credit-a")
    }

    func testNoCreditOutcomeDoesNotPretendResetSucceeded() throws {
        let rpc = client(
            #"""
            IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
            IFS= read -r ready; IFS= read -r quota
            printf '%s\n' '{"id":2,"result":{"accountId":"account-a","rateLimits":{"primary":{"usedPercent":65}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":null}]}}}'
            IFS= read -r consume
            printf '%s\n' '{"id":3,"result":{"outcome":"noCredit"}}'
            """#
        )
        XCTAssertEqual(try rpc.redeem(ResetRequest(accountID: "account-a", creditID: "credit-a")), .noCredit)
    }
}
