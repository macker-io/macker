import Darwin
import Foundation
import MackerTransport

/// Bidirectional Docker exec hijack for an interactive shell.
nonisolated final class ContainerShellSession: @unchecked Sendable {
    let execID: String
    private let socketPath: String
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "io.macker.shell.write", qos: .userInitiated)
    private let resizeQueue = DispatchQueue(label: "io.macker.shell.resize", qos: .utility)
    private var reader: HTTPReader?
    private var activeIO = 0
    private var closed = false
    private var pendingResize: (columns: Int, rows: Int)?
    private var resizeScheduled = false

    private init(execID: String, socketPath: String, reader: HTTPReader) {
        self.execID = execID
        self.socketPath = socketPath
        self.reader = reader
    }

    deinit {
        if let fd = reader?.socketFD {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        reader?.close()
        reader = nil
    }

    static func connect(socketPath: String, containerID: String, command: [String]) throws -> ContainerShellSession {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let segment = containerID.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let createdBody = try JSONSerialization.data(withJSONObject: [
            "AttachStdin": true,
            "AttachStdout": true,
            "AttachStderr": true,
            "Tty": true,
            "Env": ["TERM=xterm-256color"],
            "Cmd": command,
        ])
        var createReader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 15)
        defer { createReader.close() }
        try createReader.send(method: "POST", path: "/v1.44/containers/\(segment)/exec", body: createdBody)
        let createHead = try createReader.readHead()
        let createBody = try createReader.readBody(status: createHead.statusCode, headers: createHead.headers)
        guard (200..<300).contains(createHead.statusCode) else {
            throw ShellError(Self.message(from: createBody, status: createHead.statusCode))
        }
        struct Created: Decodable { let Id: String }
        let created = try JSONDecoder().decode(Created.self, from: createBody)

        let startBody = try JSONSerialization.data(withJSONObject: ["Detach": false, "Tty": true])
        var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 15)
        let execSegment = created.Id.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        do {
            try reader.send(
                method: "POST",
                path: "/v1.44/exec/\(execSegment)/start",
                body: startBody,
                extraHeaders: ["Connection": "Upgrade", "Upgrade": "tcp"],
                closeConnection: false
            )
            let head = try reader.readHead()
            if head.statusCode >= 400 {
                let body = try reader.readBody(status: head.statusCode, headers: head.headers)
                throw ShellError(Self.message(from: body, status: head.statusCode))
            }
            var zero = timeval()
            _ = setsockopt(reader.socketFD, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
        } catch {
            reader.close()
            throw error
        }
        return ContainerShellSession(execID: created.Id, socketPath: socketPath, reader: reader)
    }

    /// Bytes already read past the HTTP head, then the live TTY stream.
    func startReading(onOutput: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {
        let leftover: Data
        lock.lock()
        guard !closed, reader != nil else {
            lock.unlock()
            onClose()
            return
        }
        leftover = reader?.takeBuffer() ?? Data()
        lock.unlock()
        if !leftover.isEmpty { onOutput(leftover) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, let fd = self.acquireFD() else {
                onClose()
                return
            }
            defer {
                self.releaseFD()
                onClose()
            }
            var tmp = [UInt8](repeating: 0, count: 4096)
            while !self.isClosed {
                let n = tmp.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress, raw.count)
                }
                if n > 0 {
                    onOutput(Data(tmp.prefix(n)))
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                break
            }
        }
    }

    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        writeQueue.async { [weak self] in
            guard let self, let fd = self.acquireFD() else { return }
            defer { self.releaseFD() }
            data.withUnsafeBytes { raw in
                var written = 0
                guard let base = raw.baseAddress else { return }
                while written < raw.count {
                    if self.isClosed { break }
                    let n = Darwin.write(fd, base + written, raw.count - written)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    written += n
                }
            }
        }
    }

    func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return }
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        pendingResize = (columns, rows)
        let shouldSchedule = !resizeScheduled
        if shouldSchedule {
            resizeScheduled = true
        }
        lock.unlock()
        guard shouldSchedule else { return }
        resizeQueue.async { [weak self] in
            self?.drainResizes()
        }
    }

    private func drainResizes() {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let segment = execID.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        while true {
            lock.lock()
            if closed {
                pendingResize = nil
                resizeScheduled = false
                lock.unlock()
                return
            }
            guard let size = pendingResize else {
                resizeScheduled = false
                lock.unlock()
                return
            }
            pendingResize = nil
            lock.unlock()

            var reader = try? HTTPReader(socketPath: socketPath, timeoutSeconds: 5)
            defer { reader?.close() }
            try? reader?.send(method: "POST", path: "/v1.44/exec/\(segment)/resize?h=\(size.rows)&w=\(size.columns)", body: nil)
            _ = try? reader?.readHead()
        }
    }

    func close() {
        lock.lock()
        closed = true
        let fd = reader?.socketFD ?? -1
        let readerToClose: HTTPReader?
        if activeIO == 0 {
            readerToClose = reader
            reader = nil
        } else {
            readerToClose = nil
        }
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        readerToClose?.close()
    }

    private func acquireFD() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let reader else { return nil }
        activeIO += 1
        return reader.socketFD
    }

    private func releaseFD() {
        lock.lock()
        activeIO -= 1
        let readerToClose: HTTPReader?
        if closed && activeIO == 0 {
            readerToClose = reader
            reader = nil
        } else {
            readerToClose = nil
        }
        lock.unlock()
        readerToClose?.close()
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private static func message(from body: Data, status: Int) -> String {
        struct APIError: Decodable { let message: String }
        if let message = (try? JSONDecoder().decode(APIError.self, from: body))?.message, !message.isEmpty {
            return message
        }
        return "Daemon request failed (HTTP \(status))."
    }

    struct ShellError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }
}
