import Foundation

/// Waits for test child processes without blocking a Swift concurrency thread.
/// `waitUntilExit()` spins the calling thread's run loop and, on a cooperative thread, can wait
/// forever: in P15C a contract run hung for an hour after the Core it waited for had exited.
/// These waits poll with `Task.sleep` and give up at a deadline, so a stuck child fails the test
/// instead of hanging the suite. (OmniCoreTests and OmniUITests each keep a copy of this file.)
extension Process {
    /// Asks the process to stop, escalates to SIGKILL after `timeout`, and returns whether it exited.
    @discardableResult
    func stop(timeout: Duration = .seconds(5)) async -> Bool {
        if isRunning { terminate() }
        if await exited(within: timeout) { return true }
        if isRunning { kill(processIdentifier, SIGKILL) }
        return await exited(within: .seconds(2))
    }

    /// Waits for an exit that is already under way, such as a tool finishing its work.
    func exited(within timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while isRunning {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
