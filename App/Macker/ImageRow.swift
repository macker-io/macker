import Foundation
import MackerTransport

struct ImageRow: Identifiable {
    struct Reference: Identifiable {
        let id: String
        let name: String
        let tag: String?

        var displayReference: String { ImageReferenceDisplay.shortened(id) }

        init(_ reference: String) {
            id = reference
            let value = ImageReferenceDisplay.shortened(reference)
            if let separator = value.lastIndex(of: ":"), !value[separator...].contains("/") {
                name = String(value[..<separator])
                tag = String(value[value.index(after: separator)...])
            } else {
                name = value
                tag = nil
            }
        }
    }

    let id: String
    let references: [Reference]
    let size: Int64
    let platform: String?
    let platforms: [String]
    let runtimePlatform: String?
    let createdAt: Date?
    let containerCount: Int

    var name: String { references.first?.name ?? "Untagged Image" }
    var iconAssetName: String? { references.first.flatMap { ImageIconCatalog.assetName(for: $0.id) } }
    var tag: String? {
        guard let first = references.first?.tag else { return nil }
        return references.count == 1 ? first : "\(first) +\(references.count - 1)"
    }
    var shortID: String { String(id.trimmingPrefix("sha256:").prefix(12)) }
    var platformText: String { platforms.isEmpty ? "—" : platforms.joined(separator: ", ") }
    /// Abbreviate native-OS entries to architecture/variant.
    func platformLabel(_ platform: String) -> String {
        let nativeOS = runtimePlatform?.split(separator: "/").first
        guard let slash = platform.firstIndex(of: "/"), platform[..<slash] == nativeOS else { return platform }
        return String(platform[platform.index(after: slash)...])
    }
    var created: Date { createdAt ?? .distantPast }
    var inUse: Bool { containerCount > 0 }
    var exportReferences: [String] { references.isEmpty ? [id] : references.map(\.id) }

    func matches(_ query: String) -> Bool {
        query.isEmpty || ([name, id] + platforms + references.map(\.id)).contains {
            $0.localizedCaseInsensitiveContains(query)
        }
    }

    func inspectorRow(configuration: [ResourceRow.Detail], selectedPlatform: String?, variantCreated: Date?) -> ResourceRow {
        let created = variantCreated ?? (selectedPlatform == platform ? createdAt : nil)
        let details: [ResourceRow.Detail] = [
            .init(label: "Image ID", value: shortID, clipboardValue: id),
            .init(label: "Tags", value: references.isEmpty ? "None" : references.map(\.displayReference).joined(separator: "\n")),
            .init(label: "Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)),
            .init(label: "Platform", value: selectedPlatform ?? platformText),
            .init(label: "Created", value: created?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown"),
            .init(label: "Containers", value: "\(containerCount)"),
        ]
        var sections: [ResourceRow.DetailSection] = [.init(title: "", details: details)]
        if !configuration.isEmpty {
            sections.append(.init(title: "Configuration", details: configuration))
        }
        return ResourceRow(id: id, name: name, secondary: "", tertiary: "", details: details, sections: sections)
    }
}

extension DesktopDaemonClient.ImageConfiguration {
    var inspectorDetails: [ResourceRow.Detail] {
        let fields: [(String, String?)] = [
            ("Command", Self.arguments(Cmd)),
            ("Entrypoint", Self.arguments(Entrypoint)),
            ("Working Directory", WorkingDir),
            ("User", User),
            ("Exposed Ports", Self.keys(ExposedPorts)),
            ("Volumes", Self.keys(Volumes)),
        ]
        return fields.compactMap { label, value in
            guard let value, !value.isEmpty else { return nil }
            return .init(label: label, value: value)
        }
    }

    private static func arguments(_ values: [String]?) -> String? {
        guard let values, !values.isEmpty else { return nil }
        return values.joined(separator: " ")
    }

    private static func keys(_ values: [String: EmptyObject]?) -> String? {
        values?.keys.sorted().joined(separator: "\n")
    }
}

extension DaemonSnapshot {
    @MainActor func imageRows() -> [ImageRow] {
        let counts = Dictionary(grouping: containers.compactMap(\.ImageID), by: { $0 }).mapValues(\.count)
        return images.map { image in
            ImageRow(
                id: image.Id,
                references: (image.RepoTags ?? []).filter { !$0.isEmpty && $0 != "<none>:<none>" && !$0.contains("@") }
                    .sorted().map(ImageRow.Reference.init),
                size: image.Size, platform: image.Platform,
                platforms: image.Platforms ?? image.Platform.map { [$0] } ?? [],
                runtimePlatform: runtimePlatform,
                createdAt: image.Created.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil },
                containerCount: max(image.Containers ?? 0, counts[image.Id] ?? 0)
            )
        }
    }
}
