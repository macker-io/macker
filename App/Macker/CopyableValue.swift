import AppKit
import SwiftUI

/// Renders a plain value with click-to-copy feedback, without shifting its layout.
struct CopyableValue: View {
    let value: String
    let label: String
    var clipboardValue: String? = nil
    var singleLine = false
    var alignment: TextAlignment = .trailing

    @State private var hovering = false
    @State private var copied = false

    private var payload: String { clipboardValue ?? value }

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(payload, forType: .string)
        } label: {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: copied ? "checkmark" : "document.on.document")
                    .font(.system(size: 11))
                    .frame(width: 14, height: 14)
                    .opacity(hovering || copied ? 1 : 0)
                    .accessibilityHidden(true)
                Text(verbatim: value)
                    .lineLimit(singleLine ? 1 : nil)
                    .truncationMode(.tail)
                    .multilineTextAlignment(alignment)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(copied ? "Copied" : "Click to copy")
        .accessibilityLabel("Copy \(label)")
        .accessibilityValue(payload)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.3))
            if !Task.isCancelled { copied = false }
        }
    }
}
