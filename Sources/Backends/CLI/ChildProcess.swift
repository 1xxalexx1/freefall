import Foundation
import Synchronization

/// Finds an executable by absolute path, or by name on `PATH` plus the usual user bin directories.
enum ExecutableResolver {
    static func resolve(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let fm = FileManager.default
        if name.contains("/") { return fm.isExecutableFile(atPath: name) ? name : nil }
        var dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for dir in dirs where !dir.isEmpty {
            let path = dir + "/" + name
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}

/// A spawned child with piped stdio. Stdout is exposed as an async line queue, stderr is drained
/// into a bounded ring buffer so a chatty child can never block on a full pipe.
final class ChildProcess: @unchecked Sendable {
    private struct State {
        var lines: [String] = []
        var waiter: CheckedContinuation<String?, Never>?
        var eof = false
        var partial = Data()
        var stderrTail = Data()
    }

    private static let stderrLimit = 8192
    private static let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN) }()

    private let state = Mutex(State())
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let writeLock = NSLock()
    private var stdinClosed = false // guarded by writeLock

    let executable: String

    init(executable: String, arguments: [String], environment: [String: String]? = nil, cwd: URL? = nil) throws {
        _ = Self.ignoreSigpipe
        self.executable = executable
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let cwd { process.currentDirectoryURL = cwd }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.ingest(handle.availableData)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.appendStderr(data)
        }
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            throw BackendError.transport("could not launch \(executable): \(error.localizedDescription)")
        }
    }

    deinit {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        closeStdin()
        if process.isRunning {
            process.terminate()
        }
    }

    var isRunning: Bool { process.isRunning }
    var processIdentifier: Int32 { process.processIdentifier }

    var stderrTail: String {
        let data = state.withLock { $0.stderrTail }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Reading

    private func ingest(_ data: Data) {
        if data.isEmpty {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            var tail: [String] = []
            let rest = state.withLock { s -> Data in let p = s.partial; s.partial = Data(); return p }
            if !rest.isEmpty { tail.append(String(decoding: rest, as: UTF8.self)) }
            deliver(tail, eof: true)
            return
        }
        var out: [String] = []
        state.withLock { s in
            s.partial.append(data)
            while let nl = s.partial.firstIndex(of: 0x0A) {
                let lineData = s.partial[s.partial.startIndex..<nl]
                s.partial.removeSubrange(s.partial.startIndex...nl)
                var line = String(decoding: lineData, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                if !line.isEmpty { out.append(line) }
            }
        }
        if !out.isEmpty { deliver(out, eof: false) }
    }

    private func deliver(_ newLines: [String], eof: Bool) {
        let wake: (CheckedContinuation<String?, Never>, String?)? = state.withLock { s in
            s.lines.append(contentsOf: newLines)
            if eof { s.eof = true }
            guard let w = s.waiter else { return nil }
            if !s.lines.isEmpty { s.waiter = nil; return (w, s.lines.removeFirst()) }
            if s.eof { s.waiter = nil; return (w, nil) }
            return nil
        }
        if let wake { wake.0.resume(returning: wake.1) }
    }

    private func appendStderr(_ data: Data) {
        state.withLock { s in
            s.stderrTail.append(data)
            if s.stderrTail.count > Self.stderrLimit {
                s.stderrTail = Data(s.stderrTail.suffix(Self.stderrLimit))
            }
        }
    }

    /// Discards any stale unread stdout lines queued from an earlier turn or interrupt.
    @discardableResult
    func drainBufferedLines() -> Int {
        state.withLock { s in
            let dropped = s.lines.count
            s.lines.removeAll()
            return dropped
        }
    }

    /// Next stdout line, or nil once stdout hit EOF and the queue is drained.
    func nextLine() async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let immediate: (String?, Bool) = state.withLock { s in
                if !s.lines.isEmpty { return (s.lines.removeFirst(), true) }
                if s.eof { return (nil, true) }
                s.waiter = cont
                return (nil, false)
            }
            if immediate.1 { cont.resume(returning: immediate.0) }
        }
    }

    // MARK: Writing

    /// Writes raw bytes to stdin. Returns false when stdin is closed or the pipe broke.
    @discardableResult
    func write(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        writeLock.lock(); defer { writeLock.unlock() }
        guard !stdinClosed else { return false }
        let fd = stdinPipe.fileHandleForWriting.fileDescriptor
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; return false }
                offset += n
            }
            return true
        }
    }

    @discardableResult
    func writeLine(_ line: String) -> Bool { write(Data((line + "\n").utf8)) }

    func closeStdin() {
        writeLock.lock(); defer { writeLock.unlock() }
        guard !stdinClosed else { return }
        stdinClosed = true
        try? stdinPipe.fileHandleForWriting.close()
    }

    /// Sends SIGINT to the child process without closing stdin.
    func interrupt() {
        if process.isRunning {
            kill(process.processIdentifier, SIGINT)
        }
    }

    // MARK: Teardown

    /// Closes stdin, sends SIGTERM, and escalates to SIGKILL if the child outlives `grace`.
    /// Returns once the child is gone, so no orphan survives.
    func terminate(grace: Duration = .milliseconds(500)) async {
        closeStdin()
        if process.isRunning {
            process.terminate()
            let deadline = ContinuousClock.now + grace
            while process.isRunning && ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                let hard = ContinuousClock.now + .seconds(2)
                while process.isRunning && ContinuousClock.now < hard {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        deliver([], eof: true)
    }
}
