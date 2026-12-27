import Foundation
import Observation

/// Keeps one live Terminal session per running container, matching OrbStack.
@MainActor
final class ContainerTerminalStore {
    private var sessions: [String: ContainerTerminalSession] = [:]

    func session(for containerID: String) -> ContainerTerminalSession {
        if let existing = sessions[containerID] { return existing }
        let created = ContainerTerminalSession(containerID: containerID)
        sessions[containerID] = created
        return created
    }

    /// Drop sessions for stopped or removed containers so a later start is a new shell.
    func retainRunning(_ runningIDs: Set<String>) {
        for id in sessions.keys where !runningIDs.contains(id) {
            drop(id)
        }
    }

    func drop(_ containerID: String) {
        sessions.removeValue(forKey: containerID)?.discard()
    }
}

/// Live shell, SwiftTerm buffer, and reconnect state for one container.
@MainActor
@Observable
final class ContainerTerminalSession {
    let containerID: String
    let controller = ContainerTerminalController()
    private(set) var error: String?
    private(set) var connected = false
    private(set) var sessionEnded = false

    @ObservationIgnored private weak var model: DesktopModel?
    @ObservationIgnored private var shell: ContainerShellSession?
    @ObservationIgnored private var connecting = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pendingInput = Data()

    init(containerID: String) {
        self.containerID = containerID
        controller.owner = self
    }

    func bind(_ model: DesktopModel) {
        self.model = model
    }

    /// Open a shell if needed; reuse a live or exited session when returning to Terminal.
    func ensureLive() {
        guard !connected, !connecting, !sessionEnded else { return }
        startConnect(resetScreen: false)
    }

    func reconnect() {
        pendingInput.removeAll()
        startConnect(resetScreen: true)
    }

    func handleInput(_ data: Data) {
        guard !data.isEmpty else { return }
        if connected, let shell {
            shell.write(data)
            return
        }
        if sessionEnded || connecting {
            pendingInput.append(data)
            if sessionEnded { startConnect(resetScreen: true) }
        }
    }

    func discard() {
        generation += 1
        connecting = false
        pendingInput.removeAll()
        controller.session = nil
        shell?.close()
        shell = nil
        connected = false
        sessionEnded = false
        error = nil
        controller.reset()
    }

    fileprivate func endShell(_ opened: ContainerShellSession) {
        guard shell === opened else { return }
        controller.session = nil
        opened.close()
        shell = nil
        connected = false
        sessionEnded = true
        connecting = false
    }

    private func startConnect(resetScreen: Bool) {
        generation += 1
        let token = generation
        connecting = true
        error = nil
        controller.session = nil
        shell?.close()
        shell = nil
        connected = false
        if resetScreen {
            sessionEnded = false
            controller.reset()
        }
        Task { await connect(token: token) }
    }

    private func connect(token: Int) async {
        guard let model else {
            if token == generation { connecting = false }
            return
        }
        do {
            let opened = try await model.openContainerShell(containerID)
            guard token == generation else {
                opened.close()
                return
            }
            shell = opened
            controller.session = opened
            connected = true
            connecting = false
            sessionEnded = false
            error = nil
            controller.requestFocus()
            opened.resize(columns: controller.columns, rows: controller.rows)
            if !pendingInput.isEmpty {
                opened.write(pendingInput)
                pendingInput.removeAll()
            }
            opened.startReading { [weak self, weak opened] data in
                DispatchQueue.main.async {
                    guard let self, let opened, self.shell === opened else { return }
                    self.controller.feed(data)
                }
            } onClose: { [weak self, weak opened] in
                DispatchQueue.main.async {
                    guard let opened else { return }
                    self?.endShell(opened)
                }
            }
        } catch {
            guard token == generation else { return }
            connecting = false
            pendingInput.removeAll()
            self.error = error.localizedDescription
        }
    }
}
