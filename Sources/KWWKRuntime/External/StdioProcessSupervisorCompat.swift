import KWWKMCP

public typealias StdioProcessSupervisor = KWWKMCP.StdioProcessSupervisor
public typealias StdioProcessConfig = KWWKMCP.StdioProcessConfig
public typealias StdioProcessExitStatus = KWWKMCP.StdioProcessExitStatus
public typealias StdioProcessError = KWWKMCP.StdioProcessError

extension StdioProcessError {
    /// Map a low-level `StdioProcessError` into the corresponding `RuntimeError`
    /// for backward compatibility with `KWWKRuntime` callers.
    public var asRuntimeError: RuntimeError {
        switch self {
        case .unsupportedPlatform:
            return .unsupportedPlatform(runtime: "stdio-process")
        case .alreadyStarted:
            return .invalidState("StdioProcessSupervisor already started")
        case .workingDirectoryMissing(let dir):
            return .processFailed("Working directory does not exist: \(dir)")
        case .executableNotFound(let command):
            return .unavailable(runtime: command, reason: "Executable not found: \(command)")
        case .pipeFailed(let reason):
            return .processFailed("Failed to create stdio pipes: \(reason)")
        case .fileActionFailed(let reason):
            return .processFailed("posix_spawn file action failed: \(reason)")
        case .spawnFailed(let command, let reason):
            return .processFailed("posix_spawn(\(command)) failed: \(reason)")
        case .notConnected:
            return .notConnected
        case .writeFailed(let reason):
            return .processFailed("stdin write failed: \(reason)")
        }
    }
}

extension StdioProcessSupervisor {
    /// Backward-compatibility initializer for `KWWKRuntime` callers: maps
    /// `StdioProcessError` into `RuntimeError`.
    public convenience init(config: StdioProcessConfig) {
        self.init(config: config, errorMapper: { $0.asRuntimeError })
    }
}
