import AppKit
import SwiftTerm
import SwiftUI

struct ContainerTerminalView: View {
    let model: DesktopModel
    let row: ResourceRow
    @AppStorage(DesktopPreferences.terminalFontSizeKey) private var fontSize = DesktopPreferences.defaultTerminalFontSize

    var body: some View {
        if row.isRunning {
            terminal(model.terminals.session(for: row.id))
        } else {
            ContainerNotRunningView(row: row, model: model)
        }
    }

    private func terminal(_ session: ContainerTerminalSession) -> some View {
        Group {
            if let error = session.error, !session.connected, !session.sessionEnded {
                ContentUnavailableView {
                    Label("Terminal Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { session.reconnect() }
                }
            } else {
                VStack(spacing: 0) {
                    SwiftTermSurface(controller: session.controller, fontSize: fontSize)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if session.sessionEnded {
                        Divider()
                        HStack {
                            Text("Shell exited")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Reconnect") { session.reconnect() }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.bar)
                    }
                }
                .background(Color.black)
                .onAppear { session.controller.requestFocus() }
            }
        }
        .task(id: row.id) {
            session.bind(model)
            session.ensureLive()
        }
    }
}

/// Hosts a SwiftTerm view and forwards Docker exec I/O to it.
@MainActor
final class ContainerTerminalController: NSObject, TerminalViewDelegate {
    let view: TerminalView
    var session: ContainerShellSession?
    weak var owner: ContainerTerminalSession?
    private(set) var columns = 80
    private(set) var rows = 24
    private var didFocus = false

    override init() {
        view = TerminalView(
            frame: .zero,
            font: NSFont.monospacedSystemFont(ofSize: CGFloat(DesktopPreferences.defaultTerminalFontSize), weight: .regular)
        )
        super.init()
        view.terminalDelegate = self
        view.nativeForegroundColor = NSColor(calibratedWhite: 0.92, alpha: 1)
        view.nativeBackgroundColor = .black
        view.caretColor = NSColor(calibratedWhite: 0.85, alpha: 1)
        view.layer?.backgroundColor = NSColor.black.cgColor
    }

    func setFontSize(_ size: Int) {
        let range = DesktopPreferences.terminalFontSizeRange
        let points = CGFloat(min(max(size, range.lowerBound), range.upperBound))
        if view.font.pointSize != points {
            view.font = .monospacedSystemFont(ofSize: points, weight: .regular)
        }
    }

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        view.feed(byteArray: [UInt8](data)[...])
    }

    func reset() {
        didFocus = false
        view.feed(text: "\u{1b}c")
        let dims = view.getTerminal().getDims()
        columns = max(dims.cols, 2)
        rows = max(dims.rows, 2)
    }

    func requestFocus() {
        didFocus = false
        applyFocus()
        for delay in [0.05, 0.15, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.applyFocus()
            }
        }
    }

    func focusIfNeeded() {
        guard !didFocus else { return }
        applyFocus()
    }

    private func applyFocus() {
        guard let window = view.window else { return }
        if isTerminalFocused(in: window) {
            didFocus = true
            return
        }
        if window.makeFirstResponder(view) {
            didFocus = true
        }
    }

    private func isTerminalFocused(in window: NSWindow) -> Bool {
        if window.firstResponder === view { return true }
        var current = window.firstResponder as? NSView
        while let node = current {
            if node === view { return true }
            current = node.superview
        }
        return false
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        columns = max(newCols, 2)
        rows = max(newRows, 2)
        session?.resize(columns: columns, rows: rows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        owner?.handleInput(Data(data))
    }

    func scrolled(source: TerminalView, position: Double) {}

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct SwiftTermSurface: NSViewRepresentable {
    var controller: ContainerTerminalController
    var fontSize: Int

    func makeNSView(context: Context) -> Host {
        controller.setFontSize(fontSize)
        return Host(controller: controller)
    }

    func updateNSView(_ host: Host, context: Context) {
        controller.setFontSize(fontSize)
    }

    static func dismantleNSView(_ host: Host, coordinator: ()) {
        host.detachTerminal()
    }

    final class Host: NSView {
        private let controller: ContainerTerminalController

        init(controller: ContainerTerminalController) {
            self.controller = controller
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                needsLayout = true
            } else {
                detachTerminal()
            }
        }

        override func layout() {
            super.layout()
            // A transient zero-sized host must not resize the live terminal grid.
            guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
            let terminal = controller.view
            let needsAttachment = terminal.superview !== self
            if needsAttachment { terminal.removeFromSuperview() }
            if terminal.frame != bounds { terminal.frame = bounds }
            if needsAttachment {
                addSubview(terminal)
                terminal.needsDisplay = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.controller.view.superview === self else { return }
                    self.controller.focusIfNeeded()
                }
            }
        }

        func detachTerminal() {
            let terminal = controller.view
            if terminal.superview === self { terminal.removeFromSuperview() }
        }
    }
}
