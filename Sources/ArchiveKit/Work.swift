import Foundation
import os
import ProcessKit

/// Every operation has one body that runs on the calling thread and stops when its `Stop` is set. The
/// async calls run it on a thread of its own (no I/O on the caller's actor, Swift's threads stay free),
/// stopped by cancelling the task or by the caller's flag; the `Sync` calls run it in place.
enum Work {
    /// Why a body stops: the caller's flag (a stop button), read where it is and never set here, or the work's
    /// own stop (the task was cancelled). No thread watches either: Swift code asks `isCancelled` between
    /// chunks, and a running tool watches the caller's flag itself (ProcessKit) while a task cancel stops it
    /// through its handle.
    final class Stop: Sendable {
        private struct State {
            var cancelled = false
            var stopRequested = false
            var running: Shell.RunningCommand?
        }

        let caller: Shell.CancelFlag?
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(_ caller: Shell.CancelFlag? = nil) { self.caller = caller }

        var isCancelled: Bool { state.withLock { $0.cancelled } || caller?.isCancelled == true }

        /// Stops the work, and the tool it runs now, without touching the caller's flag.
        func cancel() {
            let running = state.withLock { state in
                state.cancelled = true
                return state.running
            }
            running?.stop()
        }

        /// Stops the tool running now, and only it: the work goes on (a tool past its output limit).
        func stopTool() {
            let running = state.withLock { state in
                state.stopRequested = true
                return state.running
            }
            running?.stop()
        }

        /// Runs `tool` and waits for it: the caller's flag goes to ProcessKit as `options.cancel`, and a
        /// `cancel()` reaches the command through its handle. `CancellationError` when either stopped it.
        func run(_ tool: String, _ arguments: [String], _ options: Shell.Options) throws -> Shell.Output {
            var options = options
            options.cancel = caller
            state.withLock { $0.stopRequested = false }
            let command = try Shell.start(tool, arguments, options: options)
            let stopNow = state.withLock { state in
                state.running = command
                return state.cancelled || state.stopRequested
            }
            if stopNow { command.stop() }
            let output = command.waitSync()
            state.withLock { state in
                state.running = nil
                state.stopRequested = false
            }
            if output.cancelled || isCancelled { throw CancellationError() }
            return output
        }
    }

    static func run<T: Sendable>(_ cancel: Shell.CancelFlag?, _ body: @escaping @Sendable (Stop) throws -> T) async throws -> T {
        try Task.checkCancellation()
        if cancel?.isCancelled == true { throw CancellationError() }
        let stop = Stop(cancel)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                Thread.detachNewThread {
                    continuation.resume(with: Result { try body(stop) })
                }
            }
        } onCancel: {
            stop.cancel()
        }
    }

    /// Throws `CancellationError` once the work is stopped.
    static func check(_ stop: Stop) throws {
        if stop.isCancelled { throw CancellationError() }
    }
}

/// ditto, unzip, zip, tar and chdman through ProcessKit, stopped by the work's `Stop`.
enum Tool {
    /// A tool that isn't there or can't start throws `ArchiveError.missingTool` (in the app's language), not
    /// ProcessKit's English `ShellError`.
    static func run(_ tool: String, _ arguments: [String], _ options: Shell.Options = Shell.Options(), stop: Work.Stop) throws -> Shell.Output {
        try Work.check(stop)
        do {
            return try stop.run(tool, arguments, options)
        } catch let error as ShellError {
            switch error {
            case .notFound, .couldNotStart: throw ArchiveError.missingTool((tool as NSString).lastPathComponent)
            case .timedOut(let output), .failed(let output): throw ArchiveError.toolFailed(Zip.failure(output))
            }
        }
    }

    /// Runs `tool` with its stdout written to `file`, at most `limit` bytes: past it the tool is stopped and
    /// `.tooLarge` thrown, so a lying archive can't fill the disk. `.toolFailed` when it fails.
    static func run(_ tool: String, _ arguments: [String], to file: URL, limit: UInt64, stop: Work.Stop) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try run(tool, arguments, limit: limit, stop: stop) { chunk in
            try handle.write(contentsOf: chunk)
        }
    }

    /// Runs `tool` with its stdout handed chunk by chunk to `write`, at most `limit` bytes: past it the tool
    /// is stopped and `.tooLarge` thrown. A throwing `write` stops the tool and surfaces that error even if
    /// the child exited 0 before the stop arrived.
    static func run(_ tool: String, _ arguments: [String], limit: UInt64, stop: Work.Stop,
                    write: @escaping @Sendable (Data) throws -> Void) throws {
        struct Count { var bytes: UInt64 = 0; var over = false; var writeError: (any Error)? }
        let count = OSAllocatedUnfairLock(initialState: Count())
        // Through a pipe, so each chunk is counted before it's written; ProcessKit keeps only the end of it.
        var options = Shell.Options(keepsLast: 64 << 10)
        options.onChunk = { chunk in
            let shouldWrite = count.withLock { count in
                guard !count.over, count.writeError == nil else { return false }
                guard limit - count.bytes >= UInt64(chunk.count) else { count.over = true; return false }
                count.bytes += UInt64(chunk.count)
                return true
            }
            if shouldWrite {
                do {
                    try write(chunk)
                } catch {
                    count.withLock { $0.writeError = error }
                    stop.stopTool()
                }
            } else if count.withLock({ $0.over }) {
                stop.stopTool()
            }
        }
        let output: Shell.Output
        do {
            output = try run(tool, arguments, options, stop: stop)
        } catch is CancellationError where !stop.isCancelled {
            let state = count.withLock { $0 }
            if state.over { throw ArchiveError.tooLarge }
            throw state.writeError ?? CancellationError()
        }
        let state = count.withLock { $0 }
        if state.over { throw ArchiveError.tooLarge }
        if let writeError = state.writeError { throw writeError }
        guard output.succeeded else { throw ArchiveError.toolFailed(Zip.failure(output)) }
    }
}
