import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileBrowserIcon: View {
    let name: String
    let isDirectory: Bool
    let isSymlink: Bool

    var body: some View {
        let ext = (name as NSString).pathExtension
        let type: UTType = if isDirectory { .folder }
        else if isSymlink { .symbolicLink }
        else { UTType(filenameExtension: ext) ?? .data }

        Image(nsImage: NSWorkspace.shared.icon(for: type))
            .resizable()
            .scaledToFit()
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }
}
