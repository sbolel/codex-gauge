import Darwin
import Foundation
import XCTest

@testable import QuotaCore

final class CodexClientTests: XCTestCase {
    func testLaunchPolicyAcceptsPrivateSymlinksAndRejectsUnsafeModes() throws {
        try withTemporaryDirectory { directory in
            let cli = try writeFakeCLI(in: directory, body: "exit 0")
            let link = directory.appendingPathComponent("link")
            let files = FileManager.default
            try files.createSymbolicLink(at: link, withDestinationURL: cli)
            XCTAssertEqual(CLILaunchPolicy.executable(link.path)?.path, cli.resolvingSymlinksInPath().path)
            XCTAssertNil(CLILaunchPolicy.executable("relative"))
            XCTAssertNil(CLILaunchPolicy.executable(directory.path))
            try files.setAttributes([.posixPermissions: 0o707], ofItemAtPath: cli.path)
            XCTAssertNil(CLILaunchPolicy.executable(link.path))
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            try files.setAttributes([.posixPermissions: 0o707], ofItemAtPath: directory.path)
            XCTAssertNil(CLILaunchPolicy.executable(cli.path))
        }
    }

    func testOwnershipAndAdminGroupPolicy() {
        var info = stat()
        info.st_mode = mode_t(S_IFDIR | 0o775)
        info.st_uid = geteuid()
        info.st_gid = 80
        XCTAssertTrue(CLILaunchPolicy.trusted(info, directory: true))
        info.st_gid = 20
        XCTAssertFalse(CLILaunchPolicy.trusted(info, directory: true))
        info.st_uid = geteuid() + 1
        info.st_mode = mode_t(S_IFREG | 0o755)
        XCTAssertFalse(CLILaunchPolicy.trusted(info, directory: false))
        info.st_uid = 0
        XCTAssertTrue(CLILaunchPolicy.trusted(info, directory: false))
    }

    func testLaunchEnvironmentPreservesAccountLocationWithoutUnrelatedVariables() {
        let env = CLILaunchPolicy.environment(from: [
            "GH_TOKEN": "sentinel", "OTHER": "sentinel", "NODE_OPTIONS": "sentinel",
            "PATH": "/fixture-path", "CODEX_HOME": "/fixture-home", "LANG": "en_US.UTF-8",
        ])
        XCTAssertEqual(Set(env.keys), ["HOME", "TMPDIR", "PATH", "CODEX_HOME", "LANG"])
        XCTAssertEqual(env["CODEX_HOME"], "/fixture-home")
        XCTAssertFalse(env["PATH"]!.contains("/fixture-path"))
    }

    func testPreflightFailureIsCertainAndLostReplyRemainsUnconfirmed() throws {
        let request = ResetRequest(accountID: "fixture", creditID: "credit")
        try withTemporaryDirectory { directory in
            let cli = try writeFakeCLI(in: directory, body: "exit 1")
            let client = CodexQuotaClient(executableCandidates: [cli.path], temporaryDirectory: directory, timeout: 2)
            XCTAssertThrowsError(try client.redeem(request)) {
                XCTAssertEqual($0 as? QuotaError, .resetNotSubmitted)
            }
            _ = try writeFakeCLI(
                in: directory,
                body: #"""
                printf '%s\n' '{"id":2,"result":{"accountId":"fixture","rateLimits":{"primary":{"usedPercent":42}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"credit","status":"available","resetType":"codexRateLimits","expiresAt":null}]}}}'
                IFS= read -r consume || exit 1
                # Simulate an applied transaction whose reply never reached the app.
                printf 'applied\n' >> "$5/../applied.txt"
                exit 0
                """#
            )
            XCTAssertThrowsError(try client.redeem(request)) {
                XCTAssertEqual($0 as? QuotaError, .serverExited)
            }
            let record = directory.appendingPathComponent("applied.txt")
            XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), "applied\n")
        }
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    private func writeFakeCLI(in directory: URL, body: String) throws -> URL {
        let url = directory.appendingPathComponent("fixture-codex")
        let header = #"""
        #!/bin/sh
        [ "$1" = 'app-server' ] && [ "$2" = '--listen' ] && [ "$3" = 'stdio://' ] && [ "$4" = '--log-dir' ] || exit 2
        [ -d "$5" ] && [ "$(/usr/bin/stat -f '%Lp' "$5")" = '700' ] || exit 3
        printf '%s\n' 'fixture log' > "$5/synthetic.log"
        IFS= read -r init; printf '%s\n' '{"id":1,"result":{}}'
        IFS= read -r ready; IFS= read -r quota
        case "$quota" in *'"method":"account/rateLimits/read"'*) ;; *) exit 4;; esac
        """#
        try Data((header + "\n" + body + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    func testWrapperSelectsExecutableAndCleansPrivateLogsAfterRead() throws {
        try withTemporaryDirectory { directory in
            let cli = try writeFakeCLI(
                in: directory,
                body: #"""
                printf '%s\n' '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":70}}}}'
                """#
            )
            let client = CodexQuotaClient(
                executableCandidates: [
                    directory.appendingPathComponent("missing").path, cli.path,
                ], temporaryDirectory: directory, timeout: 2
            )
            XCTAssertEqual(try client.readQuota().remainingPercent, 30)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [cli.lastPathComponent])
        }
    }

    func testWrapperRemovesPrivateLogsAfterServerError() throws {
        try withTemporaryDirectory { directory in
            let cli = try writeFakeCLI(
                in: directory,
                body: #"""
                printf '%s\n' '{"id":2,"error":{"code":-1}}'
                """#
            )
            let client = CodexQuotaClient(executableCandidates: [cli.path], temporaryDirectory: directory, timeout: 2)
            XCTAssertThrowsError(try client.readQuota()) {
                XCTAssertEqual($0 as? QuotaError, .serverRejected)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [cli.lastPathComponent])
        }
    }

    func testWrapperWithoutExecutableDoesNotUseInstalledCodexOrLeaveLogs() throws {
        try withTemporaryDirectory { directory in
            let client = CodexQuotaClient(
                executableCandidates: [directory.appendingPathComponent("missing").path], temporaryDirectory: directory,
                timeout: 2
            )
            XCTAssertThrowsError(try client.readQuota()) {
                XCTAssertEqual($0 as? QuotaError, .cliNotFound)
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    func testWrapperRedemptionUsesFreshPreflightAndExplicitRequest() throws {
        try withTemporaryDirectory { directory in
            let cli = try writeFakeCLI(
                in: directory,
                body: #"""
                printf '%s\n' '{"id":2,"result":{"accountId":"account-a","rateLimits":{"primary":{"usedPercent":65}},"rateLimitResetCredits":{"availableCount":1,"credits":[{"id":"credit-a","resetType":"codexRateLimits","status":"available","expiresAt":null}]}}}'
                IFS= read -r consume || exit 5
                case "$consume" in *'"method":"account/rateLimitResetCredit/consume"'*) ;; *) exit 6;; esac
                case "$consume" in *'"creditId":"credit-a"'*'"idempotencyKey":"fixture-key"'*) ;; *) exit 7;; esac
                printf '%s\n' '{"id":3,"result":{"outcome":"reset"}}'
                """#
            )
            let client = CodexQuotaClient(executableCandidates: [cli.path], temporaryDirectory: directory, timeout: 2)
            let request = ResetRequest(accountID: "account-a", creditID: "credit-a", idempotencyKey: "fixture-key")
            XCTAssertEqual(try client.redeem(request), .reset)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [cli.lastPathComponent])
        }
    }
}
