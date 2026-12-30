import Foundation
import KWWKAI
import NIOConcurrencyHelpers

/// Spawns an MCP server and exchanges newline-delimited JSON-RPC messages
/// over its stdin/stdout via `StdioProcessSupervisor`. Stderr is drained
/// continuously; its tail is kept for error messages (`diagnostics`).
///
/// Only available on macOS and Linux; elsewhere `start()` throws
/// `MCPError.unsupportedTransport`.
public final class MCPStdioTransport: MCPTransport, Sendable {
    /// Bytes of stderr kept for error messages.
    public static let stderrTailLimit = 4_000
    /// Grace period between SIGTERM and SIGKILL on close.
    public static let terminateGraceSeconds: Double = 2
    /// How long a server may take to exit after stdin closes before it is
    /// sent SIGTERM.
    public static let stdinCloseGraceSeconds: Double = 1
    /// How long a failure report waits for the stderr reader to catch up
    /// with a server that already exited, so the error can quote it.
    static let stderrDrainGraceSeconds: Double = 2

    public let command: String
    public let args: [String]
    public let env: [String: String]
    public let cwd: String?

    private struct State {
        var continuation: AsyncThrowingStream<JSONRPCMessage, Error>.Continuation?
        var readerTask: Task<Void, Never>?
        var closing = false
    }

    private let supervisor: StdioProcessSupervisor
    private let state = NIOLockedValueBox(State())

    /// - Parameters:
    ///   - env: Added to the inherited environment.
    ///   - cwd: Server working directory; nil inherits the process's.
    public init(command: String, args: [String] = [], env: [String: String] = [:], cwd: String? = nil) {
        self.command = command
        self.args = args
        self.env = env
        self.cwd = cwd
        self.supervisor = StdioProcessSupervisor(config: StdioProcessConfig(
            command: command,
            args: args,
            cwd: cwd,
            environment: env,
            stderrTailLimit: Self.stderrTailLimit
        ))
    }

    public var diagnostics: String? {
        let tail = supervisor.stderrTail
        return tail.isEmpty ? nil : tail
    }

    public func start() async throws -> AsyncThrowingStream<JSONRPCMessage, Error> {
        guard !state.withLockedValue({ $0.closing }) else {
            throw MCPError.connectionClosed(details: diagnostics)
        }
        let rawLines: AsyncThrowingStream<Data, Error>
        do {
            rawLines = try supervisor.start()
        } catch let error as StdioProcessError {
            throw mapError(error)
        }

        let (stream, continuation) = AsyncThrowingStream<JSONRPCMessage, Error>.makeStream()
        state.withLockedValue { $0.continuation = continuation }
        let task = Task { [self] in
            do {
                for try await line in rawLines { deliver(line: line) }
            } catch {}
            await finishAfterExit()
        }
        state.withLockedValue { $0.readerTask = task }
        return stream
    }

    public func send(_ message: JSONRPCMessage) async throws {
        let data = try message.encoded()
        guard !state.withLockedValue({ $0.closing }) else {
            throw MCPError.connectionClosed(details: diagnostics)
        }
        do {
            try supervisor.writeLine(data)
        } catch let error as StdioProcessError {
            if case .notConnected = error {
                await supervisor.waitForStderrDrain(timeoutMs: Int(Self.stderrDrainGraceSeconds * 1_000))
            } else if case .writeFailed = error {
                // A write fails (EPIPE) once the server has exited, which can
                // precede stderr EOF; wait briefly so the error quotes stderr.
                await supervisor.waitForStderrDrain(timeoutMs: Int(Self.stderrDrainGraceSeconds * 1_000))
            }
            throw mapError(error)
        }
    }

    public func close() async {
        let pending = state.withLockedValue { state -> (
            AsyncThrowingStream<JSONRPCMessage, Error>.Continuation?,
            Task<Void, Never>?
        )? in
            guard !state.closing else { return nil }
            state.closing = true
            defer { state.continuation = nil; state.readerTask = nil }
            return (state.continuation, state.readerTask)
        }
        guard let (continuation, readerTask) = pending else { return }
        continuation?.finish()
        // MCP stdio shutdown: close stdin and let the server exit on its own
        // first. Wrappers such as `npx` only reach their child through that
        // EOF; signalling the wrapper right away can orphan the real server.
        await supervisor.terminate(
            stdinCloseGraceMs: Int(Self.stdinCloseGraceSeconds * 1_000),
            graceMs: Int(Self.terminateGraceSeconds * 1_000)
        )
        readerTask?.cancel()
    }

    private func deliver(line: Data) {
        let messages: [JSONRPCMessage]
        do {
            messages = try JSONRPCMessage.decodeAll(line)
        } catch {
            // Servers sometimes log to stdout; keep the line for diagnostics
            // instead of failing the connection.
            supervisor.appendDiagnosticStderr(line + Data("\n".utf8))
            return
        }
        guard let continuation = state.withLockedValue({ $0.continuation }) else { return }
        for message in messages { continuation.yield(message) }
    }

    private func finishAfterExit() async {
        let continuation = state.withLockedValue { state -> AsyncThrowingStream<JSONRPCMessage, Error>.Continuation? in
            defer { state.continuation = nil; state.readerTask = nil }
            return state.continuation
        }
        guard let continuation else { return }
        let status = await supervisor.waitForExit(timeoutMs: 1_000)
        await supervisor.waitForStderrDrain(timeoutMs: Int(Self.stderrDrainGraceSeconds * 1_000))
        var details: [String] = []
        if let status { details.append("server exited with status \(status.code)") }
        if let tail = diagnostics { details.append(tail) }
        continuation.finish(
            throwing: MCPError.connectionClosed(details: details.isEmpty ? nil : details.joined(separator: "\n"))
        )
    }

    private func mapError(_ error: StdioProcessError) -> MCPError {
        switch error {
        case .unsupportedPlatform: .unsupportedTransport("The stdio MCP transport is not supported on this platform")
        case .alreadyStarted: .protocolError("transport already started")
        case .workingDirectoryMissing(let dir): .spawnFailed("working directory does not exist: \(dir)")
        case .executableNotFound(let cmd): .spawnFailed("command not found: \(cmd)")
        case .pipeFailed(let reason): .spawnFailed("\(command): failed to create pipes: \(reason)")
        case .fileActionFailed(let reason): .spawnFailed("posix_spawn file action failed: \(reason)")
        case .spawnFailed(let cmd, let reason): .spawnFailed("\(cmd): \(reason)")
        case .notConnected: .connectionClosed(details: diagnostics)
        case .writeFailed(let reason): .connectionClosed(details: diagnostics ?? reason)
        }
    }
}
