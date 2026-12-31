import Foundation

/// Declares concurrency lock membership for a tool.
///
/// Tools always execute in the exact order emitted or invoked by the agent —
/// tools never reorder themselves across phases or reject sibling calls based
/// on turn batches. Concurrency control is purely FIFO lock-based so native
/// loops, ACP/MCP bridges, and Code Mode scripts share identical semantics.
public struct ToolExecutionPolicy: Sendable, Hashable {
    /// Concurrency constraint applied when executing this tool.
    public enum Concurrency: Sendable, Hashable {
        /// Default: runs concurrently without waiting on any lock.
        case parallel
        /// Acquires the FIFO lock identified by `lane` in exact call order.
        /// Different tools sharing the same `lane` wait on the same lock and
        /// execute strictly in invocation order; unrelated lanes and
        /// `.parallel` tools continue concurrently.
        case serial(lane: String)
    }

    public var concurrency: Concurrency

    public init(concurrency: Concurrency = .parallel) {
        self.concurrency = concurrency
    }

    public static let `default` = ToolExecutionPolicy()

    public static func serial(lane: String) -> ToolExecutionPolicy {
        ToolExecutionPolicy(concurrency: .serial(lane: lane))
    }
}
