#if os(macOS) || os(Linux)
import Dispatch
import Foundation
import Testing
@testable import KWWKMCP
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@Suite("StdioProcessSupervisor", .serialized)
struct StdioProcessSupervisorTests {
    private static func isProcessAliveAndNotZombie(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
           let closeParen = stat.lastIndex(of: ")") {
            let afterParen = stat[stat.index(after: closeParen)...].trimmingCharacters(in: .whitespaces)
            if afterParen.first == "Z" || afterParen.first == "X" {
                return false
            }
        }
        #endif
        return true
    }

    @Test("sweeps orphaned grandchildren on leader crash even when grandchild holds stdout open")
    func sweepsGrandchildrenOnLeaderCrashEvenHoldingStdout() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-sup-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Case 1: grandchild closes stdout and leader crashes immediately.
        let closedStdoutPidFile = dir.appendingPathComponent("orphan-closed.pid")
        let crashClosedScript = """
        sleep 30 >/dev/null 2>&1 </dev/null &
        echo $! > "\(closedStdoutPidFile.path)"
        exit 1
        """
        let sup1 = StdioProcessSupervisor(config: StdioProcessConfig(
            command: "/bin/sh",
            args: ["-c", crashClosedScript],
            cwd: dir.path
        ))
        _ = try sup1.start()
        let status1 = await sup1.waitForExit()
        #expect(status1.code == 1)
        #expect(!status1.signaled)

        let orphanPid1 = try #require(
            Int32(String(contentsOf: closedStdoutPidFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        )
        let dead1 = await waitUntil(timeout: 3) {
            !Self.isProcessAliveAndNotZombie(orphanPid1)
        }
        #expect(dead1, "orphaned grandchild \(orphanPid1) must be killed by reaper killpg sweep")

        // Case 2: grandchild INHERITS and holds stdout open while leader exits.
        // The independent reaper thread must reap the leader immediately and
        // killpg-sweep the grandchild rather than blocking on stdout EOF.
        let openStdoutPidFile = dir.appendingPathComponent("orphan-open.pid")
        let crashOpenScript = """
        sleep 30 </dev/null &
        echo $! > "\(openStdoutPidFile.path)"
        exit 2
        """
        let sup2 = StdioProcessSupervisor(config: StdioProcessConfig(
            command: "/bin/sh",
            args: ["-c", crashOpenScript],
            cwd: dir.path
        ))
        let lines = try sup2.start()
        let status2 = await sup2.waitForExit(timeoutMs: 3_000)
        #expect(status2?.code == 2)

        // Drain stdout stream — must finish promptly once the grandchild is killed.
        for try await _ in lines {}

        let orphanPid2 = try #require(
            Int32(String(contentsOf: openStdoutPidFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        )
        let dead2 = await waitUntil(timeout: 3) {
            !Self.isProcessAliveAndNotZombie(orphanPid2)
        }
        #expect(dead2, "grandchild \(orphanPid2) holding stdout must be killed immediately when leader exits")
    }

    @Test("terminate from a cancelled task terminates process group cleanly without spinning")
    func cancelledTerminateDoesNotSpinAndKillsGroup() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-sup-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("grandchild.pid")
        let script = """
        trap '' TERM
        sleep 30 >/dev/null 2>&1 &
        echo $! > "\(pidFile.path)"
        sleep 30
        """
        let sup = StdioProcessSupervisor(config: StdioProcessConfig(
            command: "/bin/sh",
            args: ["-c", script],
            cwd: dir.path
        ))
        _ = try sup.start()

        let hasPid = await waitUntil(timeout: 5) {
            guard let text = try? String(contentsOf: pidFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return Int32(text) != nil
        }
        #expect(hasPid)
        let grandchildPid = try #require(
            Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        )
        #expect(Self.isProcessAliveAndNotZombie(grandchildPid))

        let startNs = DispatchTime.now().uptimeNanoseconds
        let cancelTask = Task {
            await sup.terminate(graceMs: 120)
        }
        cancelTask.cancel()
        await cancelTask.value
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000

        #expect(!sup.isRunning)
        #expect(elapsedMs >= 100, "cancelled terminate must honor grace window instead of short-circuiting")
        let dead = await waitUntil(timeout: 3) {
            !Self.isProcessAliveAndNotZombie(grandchildPid)
        }
        #expect(dead, "grandchild \(grandchildPid) must be killed by cancelled terminate()")
    }

    @Test("throws typed StdioProcessError, rejects directories in findExecutable, and supports graceful stdin-EOF shutdown")
    func errorHandlingAndGracefulStdinClose() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-sup-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(StdioProcessSupervisor.findExecutable(dir.path) == nil)

        let missingCmd = StdioProcessSupervisor(config: StdioProcessConfig(command: "/nonexistent/binary/xyz"))
        #expect(throws: StdioProcessError.executableNotFound("/nonexistent/binary/xyz")) {
            _ = try missingCmd.start()
        }
        #expect(!missingCmd.isRunning)
        #expect(throws: StdioProcessError.notConnected) {
            try missingCmd.write(Data("hi".utf8))
        }

        let missingDir = dir.appendingPathComponent("does-not-exist").path
        let badCwd = StdioProcessSupervisor(config: StdioProcessConfig(command: "/bin/sh", cwd: missingDir))
        #expect(throws: StdioProcessError.workingDirectoryMissing(missingDir)) {
            _ = try badCwd.start()
        }

        // Process that exits cleanly on stdin EOF should exit before SIGTERM during stdinCloseGraceMs.
        let catSup = StdioProcessSupervisor(config: StdioProcessConfig(command: "/bin/cat", cwd: dir.path))
        _ = try catSup.start()
        #expect(throws: StdioProcessError.alreadyStarted) {
            _ = try catSup.start()
        }
        await catSup.terminate(stdinCloseGraceMs: 2_000, graceMs: 1_000)
        let status = await catSup.waitForExit()
        #expect(status.code == 0)
        #expect(!status.signaled)
        #expect(!catSup.isRunning)
    }
}
#endif
