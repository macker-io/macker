import ContainerEngine
import Darwin
import Foundation

/// Host-side signal proxy for non-TTY sessions. TTY sessions get Ctrl-C as stdin `0x03`.
struct ProcessSignalProxy {
    static let forwarded: [(Int32, String)] = [
        (SIGINT, "SIGINT"),
        (SIGTERM, "SIGTERM"),
        (SIGHUP, "SIGHUP"),
        (SIGQUIT, "SIGQUIT"),
    ]

    private let sources: [DispatchSourceSignal]
    private let posixSignals: [Int32]

    init(enabled: Bool, killPath: String) {
        self.init(enabled: enabled) { name in
            _ = try? DaemonAPI.post("\(killPath)?signal=\(name)")
        }
    }

    init(
        enabled: Bool,
        signals: [(Int32, String)] = forwarded,
        handle: @escaping (String) -> Void
    ) {
        guard enabled else {
            sources = []
            posixSignals = []
            return
        }
        posixSignals = signals.map(\.0)
        sources = signals.map { sig, name in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global())
            source.setEventHandler { handle(name) }
            source.resume()
            return source
        }
    }

    func restore() {
        sources.forEach { $0.cancel() }
        for sig in posixSignals {
            signal(sig, SIG_DFL)
        }
    }
}

enum TerminalIO {
    private nonisolated(unsafe) static var savedTermios = termios()
    private nonisolated(unsafe) static var hasSavedTermios = false

    private static let restoreOnTerminate: @convention(c) (Int32) -> Void = { sig in
        if TerminalIO.hasSavedTermios {
            var restore = TerminalIO.savedTermios
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &restore)
            TerminalIO.hasSavedTermios = false
        }
        signal(sig, SIG_DFL)
        raise(sig)
    }

    static func makeRaw() -> () -> Void {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return {} }
        savedTermios = original
        hasSavedTermios = true
        signal(SIGTERM, restoreOnTerminate)
        signal(SIGHUP, restoreOnTerminate)
        var raw = original
        cfmakeraw(&raw)
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        return {
            signal(SIGTERM, SIG_DFL)
            signal(SIGHUP, SIG_DFL)
            hasSavedTermios = false
            var restore = original
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &restore)
        }
    }

    static func windowSize() -> (height: Int, width: Int)? {
        var size = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_row > 0, size.ws_col > 0 else {
            return nil
        }
        return (Int(size.ws_row), Int(size.ws_col))
    }

    static func watchResize(_ handler: @escaping (Int, Int) -> Void) -> DispatchSourceSignal {
        signal(SIGWINCH, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: DispatchQueue.global())
        source.setEventHandler {
            if let size = windowSize() {
                handler(size.height, size.width)
            }
        }
        source.setCancelHandler {
            signal(SIGWINCH, SIG_DFL)
        }
        source.resume()
        return source
    }
}

final class HijackStdinRelay: @unchecked Sendable {
    private let cancelReadFD: Int32
    private let cancelWriteFD: Int32
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stopped = false
    private var _detached = false

    var detached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _detached
    }

    fileprivate init(fd: Int32, detachKeys: [UInt8]?) {
        var fds: [Int32] = [-1, -1]
        if pipe(&fds) == 0 {
            cancelReadFD = fds[0]
            cancelWriteFD = fds[1]
            _ = fcntl(cancelReadFD, F_SETFD, FD_CLOEXEC)
            _ = fcntl(cancelWriteFD, F_SETFD, FD_CLOEXEC)
        } else {
            cancelReadFD = -1
            cancelWriteFD = -1
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { self.done.signal() }
            var scanner = DetachScanner(keys: detachKeys ?? [])
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                if self.cancelReadFD >= 0 {
                    var pollFDs = [
                        pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                        pollfd(fd: self.cancelReadFD, events: Int16(POLLIN), revents: 0),
                    ]
                    let ready = poll(&pollFDs, 2, -1)
                    if ready < 0 {
                        if errno == EINTR { continue }
                        return
                    }
                    if pollFDs[1].revents != 0 {
                        return
                    }
                    if pollFDs[0].revents == 0 { continue }
                }
                let n = buf.withUnsafeMutableBytes { raw in
                    Darwin.read(STDIN_FILENO, raw.baseAddress, raw.count)
                }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    let rest = scanner.flush()
                    if !rest.isEmpty, !HijackIO.writeFD(fd, Data(rest)) { return }
                    break
                }
                let bytes = Array(buf.prefix(n))
                let (out, detach) = scanner.ingest(bytes)
                if !out.isEmpty, !HijackIO.writeFD(fd, Data(out)) { return }
                if detach {
                    self.lock.lock()
                    self._detached = true
                    self.lock.unlock()
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                    return
                }
            }
            _ = Darwin.shutdown(fd, SHUT_WR)
        }
    }

    func stopAndWait() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        guard !alreadyStopped else { return }
        if cancelWriteFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(cancelWriteFD, &byte, 1)
        }
        done.wait()
        if cancelReadFD >= 0 { Darwin.close(cancelReadFD) }
        if cancelWriteFD >= 0 { Darwin.close(cancelWriteFD) }
    }
}

enum HijackIO {
    /// Docker hijack stdin: raw bytes in TTY and non-TTY mode alike; at EOF the write side
    /// is shut down so the daemon closes the process stdin while output keeps flowing.
    static func copyStdin(to fd: Int32, detachKeys: [UInt8]? = nil) -> HijackStdinRelay {
        HijackStdinRelay(fd: fd, detachKeys: detachKeys)
    }

    static func writeOutput(_ data: Data, tty: Bool, pending: inout Data) {
        if tty {
            try? FileHandle.standardOutput.write(contentsOf: data)
            return
        }
        pending.append(data)
        let pulled = DockerStdio.pullFrames(&pending)
        for frame in pulled.frames where frame.stream == 1 || frame.stream == 2 {
            let handle = frame.stream == 2 ? FileHandle.standardError : FileHandle.standardOutput
            try? handle.write(contentsOf: frame.payload)
        }
    }

    @discardableResult
    static func writeFD(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var written = 0
            let total = raw.count
            guard let base = raw.baseAddress else { return true }
            while written < total {
                let n = Darwin.write(fd, base + written, total - written)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                written += n
            }
            return true
        }
    }
}

enum DetachKeys {
    static let `default`: [UInt8] = [0x10, 0x11]

    static func parse(_ spec: String) throws -> [UInt8] {
        let parts = spec.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
            throw CLIError.http("invalid detach keys: \(spec)")
        }
        return try parts.map { token in
            if token.hasPrefix("ctrl-") {
                let letter = token.dropFirst(5)
                guard letter.count == 1, let scalar = letter.utf8.first, (97...122).contains(scalar) else {
                    throw CLIError.http("invalid detach keys: \(spec)")
                }
                return scalar - 96
            }
            guard token.utf8.count == 1, let scalar = token.utf8.first else {
                throw CLIError.http("invalid detach keys: \(spec)")
            }
            return scalar
        }
    }
}

private struct DetachScanner {
    let keys: [UInt8]
    private var pending: [UInt8] = []

    init(keys: [UInt8]) {
        self.keys = keys
    }

    mutating func ingest(_ bytes: [UInt8]) -> (emitted: [UInt8], detach: Bool) {
        guard !keys.isEmpty else { return (bytes, false) }
        var emitted: [UInt8] = []
        for byte in bytes {
            pending.append(byte)
            if pending.elementsEqual(keys) {
                return (emitted, true)
            }
            while !pending.isEmpty && !keys.starts(with: pending) {
                emitted.append(pending.removeFirst())
            }
        }
        return (emitted, false)
    }

    mutating func flush() -> [UInt8] {
        let rest = pending
        pending = []
        return rest
    }
}
