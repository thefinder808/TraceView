import Foundation

/// Streams a remote log by spawning `/usr/bin/ssh` and reading the stdout of
/// a remote follow command (`tail -F`, `journalctl -f`, …). Mirrors
/// `UnifiedLogStream`'s shape — `onNewLines` callback, 100ms batch flush,
/// `start`/`stop`/`deinit` — and adds connection-state reporting plus
/// auto-reconnect with exponential backoff so a deploy/reboot doesn't
/// silently kill the tail.
///
/// Auth rides entirely on the OS ssh client: `~/.ssh` keys, ssh-agent,
/// `known_hosts`, `~/.ssh/config`. We pass `BatchMode=yes` so a missing key
/// fails fast instead of hanging on a password prompt, and we never disable
/// `StrictHostKeyChecking` — an untrusted host fails with an actionable
/// message rather than opening a MITM window.
final class RemoteLogStream {
    private let bufferQueue = DispatchQueue(label: "com.traceview.remotestream.buffer")

    private var connection: RemoteConnection?
    private var process: Process?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var flushTimer: DispatchSourceTimer?

    private var pendingLines: [String] = []
    private var lineSplitter = UTF8LineSplitter()
    private var stderrBuffer = ""
    /// Set by `start(connection:followOnly:)` when the caller already shows
    /// this source's backlog (a retry of a tab that has rows), so even the
    /// first launch skips it.
    private var startFollowOnly = false

    /// Bumped on every (re)launch and on stop(). Stale termination handlers
    /// and delayed callbacks compare against it and bail if it moved.
    private var generation = 0
    private var isStopped = false
    /// True once the CURRENT attempt has confirmed a session.
    private var hasConnected = false
    /// True once ANY attempt in this start() session has connected. Gates
    /// follow-only reconnects (no backlog replay) and disables the initial-
    /// connect attempt cap (an established connection retries indefinitely).
    private var everConnected = false
    private var reconnectAttempt = 0

    /// Give up on a NEVER-connected target after this many failed attempts
    /// so a typo'd/unreachable host that doesn't emit a recognized fatal
    /// error can't spin forever. Once connected, reconnects are unbounded.
    static let maxInitialConnectAttempts = 6

    /// Passed to ssh as `ConnectTimeout`. ssh gives up on a host that does
    /// not answer within this many seconds and exits 255.
    static let connectTimeoutSeconds = 10

    /// A session with no output yet counts as connected once ssh has stayed
    /// up longer than its own connect timeout: by then ssh has either
    /// connected or exited. A shorter wait would call a host that is still
    /// being dialled "connected" and lift the attempt cap above.
    static let connectedGrace = TimeInterval(connectTimeoutSeconds + 2)

    /// ssh's exit status for its own errors (connection refused, timed
    /// out, dropped, auth failed). Every other status is the remote
    /// command's own exit status.
    static let sshErrorStatus: Int32 = 255

    var onNewLines: (([String]) -> Void)?
    var onStateChange: ((RemoteConnectionState) -> Void)?
    /// The last few stderr lines of the running session, sent each time
    /// stderr grows. A remote `tail -F` on a missing or unreadable file
    /// keeps running and only says so on stderr, so the caller needs this
    /// to explain an empty tab.
    var onStderr: ((String) -> Void)?

    // MARK: - Lifecycle

    /// `followOnly: true` skips the backlog even on the first launch (the
    /// generated `tail` asks for 0 lines); use it when restarting a tab that
    /// already shows the earlier lines.
    func start(connection: RemoteConnection, followOnly: Bool = false) {
        stop()
        bufferQueue.async { [weak self] in
            guard let self else { return }
            self.connection = connection
            self.isStopped = false
            self.everConnected = false
            self.startFollowOnly = followOnly
            self.reconnectAttempt = 0
            self.launch()
        }
    }

    func stop() {
        bufferQueue.async { [weak self] in
            guard let self else { return }
            self.isStopped = true
            self.generation &+= 1
            self.teardownProcess()
            self.pendingLines.removeAll()
            self.lineSplitter = UTF8LineSplitter()
            self.stderrBuffer = ""
        }
    }

    var isRunning: Bool { process?.isRunning ?? false }

    deinit {
        // deinit can't safely bounce through the async queue; tear down directly.
        flushTimer?.cancel()
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        process?.terminate()
    }

    // MARK: - Launch (runs on bufferQueue)

    private func launch() {
        guard let connection, case .ssh(let cfg) = connection.kind else { return }
        teardownProcess()
        hasConnected = false
        lineSplitter = UTF8LineSplitter()
        stderrBuffer = ""
        generation &+= 1
        let gen = generation

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = Self.sshArguments(for: cfg, followOnly: everConnected || startFollowOnly)

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        outputPipe = outPipe
        errorPipe = errPipe

        let timer = DispatchSource.makeTimerSource(queue: bufferQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.flushPendingLines() }
        timer.resume()
        flushTimer = timer

        // Raw bytes go through UTF8LineSplitter: decoding each pipe chunk on
        // its own drops the whole chunk whenever a read ends inside a
        // multi-byte character.
        outPipe.fileHandleForReading.readabilityHandler = { [weak self, bufferQueue] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            bufferQueue.async {
                guard let self, self.generation == gen else { return }
                self.appendOutput(self.lineSplitter.append(data))
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self, bufferQueue] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            bufferQueue.async {
                guard let self, self.generation == gen else { return }
                self.appendStderr(text)
                let latest = Self.lastLines(of: self.stderrBuffer, count: 3)
                guard !latest.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.onStderr?(latest)
                }
            }
        }

        proc.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            guard let self else { return }
            self.bufferQueue.async {
                guard self.generation == gen, !self.isStopped else { return }
                self.handleTermination(status: status)
            }
        }

        process = proc
        emitState(.connecting)

        do {
            try proc.run()
        } catch {
            teardownProcess()
            emitState(.failed("Could not launch ssh: \(error.localizedDescription)"))
            return
        }

        // Output marks the session connected at once (flushPendingLines).
        // A quiet log has none, so also call it connected once ssh has
        // outlived its own connect timeout: an unreachable host has exited
        // by then, so it can't be mistaken for a live session.
        bufferQueue.asyncAfter(deadline: .now() + Self.connectedGrace) { [weak self] in
            guard let self, self.generation == gen, !self.isStopped else { return }
            if self.process?.isRunning == true, !self.hasConnected {
                self.markConnected()
            }
        }
    }

    private func handleTermination(status: Int32) {
        // Drain any stderr still buffered in the pipe BEFORE teardown. The
        // stderr readabilityHandler delivers asynchronously and has no
        // ordering guarantee against this termination handler, so the final
        // chunk (e.g. "Permission denied") that decides fatal-vs-transient
        // may not have arrived yet. Without this drain, a permanent auth /
        // host-key failure can be misclassified as transient and reconnect
        // forever. The child's stderr write end is closed (it has exited),
        // so this read returns immediately.
        if let errFH = errorPipe?.fileHandleForReading {
            errFH.readabilityHandler = nil
            let remaining = errFH.readDataToEndOfFile()
            if !remaining.isEmpty {
                appendStderr(String(decoding: remaining, as: UTF8.self))
            }
        }
        // A last line with no trailing newline is still a line.
        appendOutput(lineSplitter.finish())
        flushPendingLines()
        let stderr = stderrBuffer
        teardownProcess()

        reconnectAttempt += 1
        let action = Self.terminationAction(
            status: status,
            stderr: stderr,
            everConnected: everConnected,
            attempt: reconnectAttempt
        )
        if case .fail(let message) = action {
            emitState(.failed(message))
            return
        }

        // Transient (network blip, sshd restart, reboot). Reconnect with backoff.
        let delay = Self.backoffDelay(attempt: reconnectAttempt)
        emitState(.reconnecting)
        let gen = generation
        bufferQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == gen, !self.isStopped else { return }
            self.launch()
        }
    }

    private func markConnected() {
        hasConnected = true
        everConnected = true
        reconnectAttempt = 0
        emitState(.connected)
    }

    private func teardownProcess() {
        flushTimer?.cancel()
        flushTimer = nil
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil
        outputPipe = nil
        errorPipe = nil
    }

    // MARK: - Flush (runs on bufferQueue)

    private func appendOutput(_ lines: [String]) {
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        pendingLines.append(contentsOf: nonEmpty)
    }

    /// Keeps only the most recent stderr: a remote `tail -F` can complain
    /// for as long as it runs, and only the tail is ever shown or classified.
    private func appendStderr(_ text: String) {
        stderrBuffer += text
        if stderrBuffer.count > 8_192 {
            stderrBuffer = String(stderrBuffer.suffix(8_192))
        }
    }

    private func flushPendingLines() {
        guard !pendingLines.isEmpty else { return }
        let batch = pendingLines
        pendingLines.removeAll(keepingCapacity: true)
        if !hasConnected { markConnected() }
        DispatchQueue.main.async { [weak self] in
            self?.onNewLines?(batch)
        }
    }

    private func emitState(_ state: RemoteConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }

    // MARK: - SSH argv + error classification

    static func sshArguments(for cfg: SSHConfig, followOnly: Bool = false) -> [String] {
        var args = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=\(connectTimeoutSeconds)",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-T",
        ]
        if let port = cfg.port {
            args += ["-p", String(port)]
        }
        // "--" ends ssh's options, so a target that starts with "-" (say
        // `-oProxyCommand=…`, which would run a local command) is read as
        // a host name, which ssh then refuses, instead of as an option.
        args.append("--")
        args.append(cfg.target)
        args.append(cfg.effectiveRemoteCommand(followOnly: followOnly))
        return args
    }

    enum TerminationAction: Equatable {
        case reconnect
        case fail(String)
    }

    /// What to do once ssh has exited. `attempt` counts this failure.
    ///
    /// Only exit status 255 (ssh's own error) can be a dropped connection
    /// worth retrying. Any other status means the remote command itself
    /// finished: rerunning it would append the same output again, and a
    /// command that doesn't follow (`docker logs web`, `cat file`) would do
    /// that forever.
    static func terminationAction(status: Int32, stderr: String,
                                  everConnected: Bool, attempt: Int) -> TerminationAction {
        guard status == sshErrorStatus else {
            return .fail(endedMessage(status: status, stderr: stderr))
        }
        if let fatal = fatalMessage(from: stderr) {
            return .fail(fatal)
        }
        // A target that has never connected and isn't emitting a recognized
        // fatal error (e.g. an unreachable IP that just times out) gives up
        // after a bounded number of tries instead of spinning forever. An
        // already-established connection is exempt — it reconnects unbounded.
        if !everConnected && attempt > maxInitialConnectAttempts {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .fail(detail.isEmpty
                ? "Could not connect after several attempts. Check the host, path, and that your key is loaded (ssh-add)."
                : detail)
        }
        return .reconnect
    }

    /// Message for a remote command that ended on its own.
    static func endedMessage(status: Int32, stderr: String) -> String {
        let detail = lastLines(of: stderr, count: 3)
        var message = status == 0
            ? "The remote command finished. Use a command that keeps following (tail -F, journalctl -f, docker logs -f) to stream."
            : "The remote command exited with status \(status)."
        if !detail.isEmpty { message += "\n" + detail }
        return message
    }

    /// The last `count` non-blank lines of `text`, joined by newlines.
    static func lastLines(of text: String, count: Int) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(count)
            .joined(separator: "\n")
    }

    /// Returns an actionable message for errors that retrying won't fix, or
    /// nil if the failure looks transient (so the caller should reconnect).
    /// Only meaningful for ssh's own errors (exit 255): a remote command's
    /// "Permission denied" on a file is not an ssh auth failure.
    static func fatalMessage(from stderr: String) -> String? {
        let s = stderr.lowercased()
        if s.contains("host key verification failed") || s.contains("remote host identification has changed") {
            return "Host not trusted. Connect once in Terminal (ssh \u{2026}) to add it to known_hosts, then retry."
        }
        if s.contains("permission denied") {
            return "Authentication failed. Add your key with `ssh-add`, or check the username/host."
        }
        if s.contains("hostname contains invalid characters") {
            return "Invalid host name. Use a ~/.ssh/config alias or user@host."
        }
        if s.contains("could not resolve hostname") || s.contains("name or service not known") {
            return "Could not resolve host. Check the target (and ~/.ssh/config)."
        }
        if s.contains("bad configuration") || (s.contains("no such file or directory") && s.contains("identityfile")) {
            return "SSH configuration error:\n\(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        return nil
    }

    static func backoffDelay(attempt: Int) -> TimeInterval {
        let capped = min(max(attempt, 1), 6)         // 2^5 = 32 → clamped to 30 below
        return min(30, pow(2.0, Double(capped - 1))) // 1, 2, 4, 8, 16, 30, 30…
    }
}
