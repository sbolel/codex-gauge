import Darwin
import Foundation

public struct CodexQuotaClient: Sendable {
    private let executableCandidates: [String]
    private let temporaryDirectory: URL
    private let timeout: TimeInterval

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(
            executableCandidates: [
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex",
                home.appendingPathComponent(".local/bin/codex").path,
            ],
            temporaryDirectory: FileManager.default.temporaryDirectory,
            timeout: 20
        )
    }

    init(executableCandidates: [String], temporaryDirectory: URL, timeout: TimeInterval) {
        self.executableCandidates = executableCandidates
        self.temporaryDirectory = temporaryDirectory
        self.timeout = timeout
    }

    public func readQuota() throws -> QuotaSnapshot {
        try withClient { try $0.readQuota() }
    }

    /// Called only after explicit confirmation in the app; never called by periodic refresh.
    public func redeem(_ request: ResetRequest) throws -> ResetOutcome {
        var submissionStarted = false
        do {
            return try withClient { client in
                try client.redeem(request) { submissionStarted = true }
            }
        } catch {
            if submissionStarted || error as? QuotaError == .resetNoLongerAvailable {
                throw error
            }
            throw QuotaError.resetNotSubmitted
        }
    }

    private func withClient<T>(_ body: (QuotaRPCClient) throws -> T) throws -> T {
        guard let cli = executableCandidates.lazy.compactMap(CLILaunchPolicy.executable).first else {
            throw QuotaError.cliNotFound
        }
        let logDirectory = temporaryDirectory.appendingPathComponent(
            "CodexQuota-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: logDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: logDirectory) }
        let client = QuotaRPCClient(
            executableURL: cli,
            arguments: ["app-server", "--listen", "stdio://", "--log-dir", logDirectory.path], timeout: timeout
        )
        return try body(client)
    }
}

struct QuotaRPCClient: Sendable {
    let executableURL: URL
    let arguments: [String]
    let timeout: TimeInterval

    func readQuota() throws -> QuotaSnapshot {
        try withSession { send, receive in
            try send(["id": 2, "method": "account/rateLimits/read"], {})
            return try QuotaSnapshot.decode(receive(2))
        }
    }

    func redeem(_ request: ResetRequest, submissionStarted: @escaping () -> Void = {}) throws -> ResetOutcome {
        try withSession { send, receive in
            // Re-read on the same signed-in connection immediately before spending.
            try send(["id": 2, "method": "account/rateLimits/read"], {})
            let current = try QuotaSnapshot.decode(receive(2))
            guard current.canRedeem(request, at: Date()) else {
                throw QuotaError.resetNoLongerAvailable
            }
            try send(
                [
                    "id": 3, "method": "account/rateLimitResetCredit/consume",
                    "params": ["creditId": request.creditID, "idempotencyKey": request.idempotencyKey],
                ], submissionStarted
            )
            // Do not retry a spend automatically, including timeout or connection failure.
            return try ResetOutcome.decode(receive(3))
        }
    }

    private func withSession<T>(
        _ body: (_ send: ([String: Any], () -> Void) throws -> Void, _ receive: (Int) throws -> Data) throws -> T
    ) throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = CLILaunchPolicy.environment(from: ProcessInfo.processInfo.environment)
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        let io = try RPCIO(reader: reader.fileDescriptor, writer: writer.fileDescriptor, deadline: deadline)
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        let cleanup = DispatchWorkItem {
            try? writer.close()
            try? reader.close()
            guard process.isRunning else {
                return
            }
            process.terminate()
            if finished.wait(timeout: .now() + 0.3) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                // Foundation reaps the owned child even if this bounded wait expires.
                _ = finished.wait(timeout: .now() + 0.1)
            }
        }
        // A late launch must never receive even the handshake. Defer its cleanup
        // until run() returns so the parent cannot close pipes mid-launch.
        let launch = DispatchWorkItem { try? process.run() }
        let queue = DispatchQueue.global(qos: .utility)
        queue.async(execute: launch)
        guard launch.wait(timeout: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime)) == .success else {
            launch.notify(queue: queue, execute: cleanup)
            throw QuotaError.timedOut
        }
        defer { cleanup.perform() }
        guard process.processIdentifier > 0 else {
            throw QuotaError.serverExited
        }
        var pending = Data()
        var totalBytes = 0
        func send(_ message: [String: Any], onFirstWrite: () -> Void = {}) throws {
            var data = try JSONSerialization.data(
                withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes]
            )
            data.append(0x0a)
            try io.write(data, onFirstWrite: onFirstWrite)
        }
        func receive(_ requestedID: Int) throws -> Data {
            while true {
                while let newline = pending.firstIndex(of: 0x0a) {
                    try io.checkDeadline()
                    let line = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       let id = object["id"] as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID(),
                       id as? Int == requestedID
                    {
                        if object["error"] != nil {
                            throw QuotaError.serverRejected
                        }
                        guard object["result"] != nil else {
                            throw QuotaError.invalidResponse
                        }
                        return line
                    }
                }
                try io.wait(for: reader.fileDescriptor, events: Int16(POLLIN))
                var bytes = [UInt8](repeating: 0, count: 4096)
                let readCount = bytes.withUnsafeMutableBytes {
                    Darwin.read(reader.fileDescriptor, $0.baseAddress, $0.count)
                }
                if readCount == 0 {
                    throw QuotaError.serverExited
                }
                if readCount < 0 {
                    if errno == EINTR || errno == EAGAIN {
                        continue
                    }
                    throw QuotaError.serverExited
                }
                totalBytes += readCount
                guard totalBytes <= 1_048_576 else {
                    throw QuotaError.invalidResponse
                }
                pending.append(contentsOf: bytes.prefix(readCount))
            }
        }
        try send([
            "id": 1, "method": "initialize", "params": ["clientInfo": ["name": "codex-quota", "version": "0.1.0"]],
        ])
        _ = try receive(1)
        try send(["method": "initialized"])
        return try body(send, receive)
    }
}

/// Nonblocking parent endpoints share one deadline across the entire session.
struct RPCIO {
    private let writer: Int32
    private let deadline: TimeInterval

    init(reader: Int32, writer: Int32, deadline: TimeInterval) throws {
        self.writer = writer
        self.deadline = deadline
        for fd in [reader, writer] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw QuotaError.serverExited
            }
        }
        guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0 else {
            throw QuotaError.serverExited
        }
    }

    func checkDeadline() throws {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            throw QuotaError.timedOut
        }
    }

    func wait(for fd: Int32, events: Int16) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                throw QuotaError.timedOut
            }
            let count = Darwin.poll(&descriptor, 1, Int32(max(1, min(250, remaining * 1000))))
            if count == 0 || (count < 0 && errno == EINTR) {
                continue
            }
            guard count > 0, descriptor.revents & events != 0 else {
                throw QuotaError.serverExited
            }
            try checkDeadline()
            return
        }
    }

    func write(_ data: Data, onFirstWrite: () -> Void = {}) throws {
        guard data.count <= 8192 else {
            throw QuotaError.invalidResponse
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(for: writer, events: Int16(POLLOUT))
                let count = Darwin.write(writer, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && (errno == EINTR || errno == EAGAIN) {
                    continue
                }
                guard count > 0 else {
                    throw QuotaError.serverExited
                }
                // Even a partial consume write leaves us unable to guarantee non-submission.
                if offset == 0 {
                    onFirstWrite()
                }
                offset += count
            }
        }
    }
}
