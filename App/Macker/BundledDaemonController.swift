import Darwin
import Foundation
import OSLog

/// Launches and stops the `mackerd` binary bundled inside `Macker.app`.
///
/// Only runs when the app targets its default Application Support socket and no
/// external `mackerd` (such as the CLI LaunchAgent) is already listening.
final class BundledDaemonController {
    private static let log = Logger(subsystem: "io.macker.app", category: "BundledDaemon")
    private var process: Process?

    var bundledBinaryURL: URL? {
        let base = Bundle.main.bundleURL
        let candidates = [
            base.appendingPathComponent("Contents/Helpers/mackerd"),
            base.appendingPathComponent("Contents/MacOS/mackerd"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    var isRunningManagedProcess: Bool {
        process?.isRunning == true
    }

    @discardableResult
    func startIfNeeded(socketSource: DesktopDaemonClient.SocketSource) -> Bool {
        guard socketSource == .applicationSupport else { return false }
        if process?.isRunning == true { return true }
        guard let binary = bundledBinaryURL else { return false }

        let proc = Process()
        proc.executableURL = binary
        proc.standardInput = FileHandle.nullDevice

        let logHandle = Self.openLogFile()
        proc.standardOutput = logHandle ?? FileHandle.nullDevice
        proc.standardError = logHandle ?? FileHandle.nullDevice
        proc.terminationHandler = { [weak self] terminated in
            let status = terminated.terminationStatus
            Self.log.info("Bundled mackerd exited with status \(status)")
            Task { @MainActor [weak self] in
                if self?.process === terminated {
                    self?.process = nil
                }
            }
        }

        do {
            try proc.run()
            // The child process inherited its own copy of the descriptor.
            try? logHandle?.close()
            process = proc
            Self.log.info("Started bundled mackerd (pid \(proc.processIdentifier))")
            return true
        } catch {
            try? logHandle?.close()
            Self.log.error("Failed to launch bundled mackerd: \(error.localizedDescription)")
            return false
        }
    }

    /// Gracefully stops the daemon only when this app instance launched it.
    func stopIfManaged() {
        guard let proc = process else { return }
        process = nil
        guard proc.isRunning else { return }

        proc.terminate()
        let deadline = Date().addingTimeInterval(4)
        while proc.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            proc.waitUntilExit()
        }
    }

    private static func openLogFile() -> FileHandle? {
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = library.appendingPathComponent("Logs/Macker", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let logURL = dir.appendingPathComponent("mackerd.log")
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: logURL)
            try handle.seekToEnd()
            return handle
        } catch {
            return nil
        }
    }
}
