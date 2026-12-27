import SwiftUI

struct CreateContainerSheet: View {
    let model: DesktopModel
    @FocusState private var focusImage: Bool
    @State private var image = ""
    @State private var platform = ""
    @State private var name = ""
    @State private var autoRemove = false
    @State private var restart = RestartPolicy.no
    @State private var start = true
    @State private var environment: [EnvironmentDraft] = []
    @State private var ports: [PortDraft] = []
    @State private var mounts: [MountDraft] = []
    @State private var command = ""
    @State private var entrypoint = ""
    @State private var workingDirectory = ""
    @State private var showsEnvironment = false
    @State private var showsPorts = false
    @State private var showsMounts = false
    @State private var showsProcess = false
    @State private var showsResources = false
    @State private var cpuCount = ""
    @State private var memoryMiB = ""

    private struct EnvironmentDraft: Identifiable {
        let id = UUID()
        var key = ""
        var value = ""

        var assignment: String? {
            let name = key.trimmed
            guard !name.isEmpty, !name.contains("="), !name.contains(where: \.isWhitespace) else { return nil }
            return "\(name)=\(value)"
        }
    }

    private struct PortDraft: Identifiable {
        let id = UUID()
        var host = ""
        var container = ""
        var hostIP = "127.0.0.1"
        var protocolName = "tcp"

        var value: DesktopDaemonClient.NewContainer.Port? {
            guard let target = UInt16(container.trimmed), target > 0,
                  let published = host.trimmed.isEmpty ? 0 : UInt16(host.trimmed) else { return nil }
            return .init(containerPort: target, hostPort: published, hostIP: hostIP.trimmed, protocolName: protocolName)
        }
    }

    private struct MountDraft: Identifiable {
        let id = UUID()
        var type = "volume"
        var source = ""
        var target = ""
        var readOnly = false

        var value: DesktopDaemonClient.NewContainer.Mount? {
            guard target.trimmed.hasPrefix("/"), target.trimmed != "/",
                  type != "bind" || source.trimmed.hasPrefix("/") else { return nil }
            return .init(type: type, source: source.trimmed, target: target.trimmed, readOnly: readOnly)
        }
    }

    private enum RestartPolicy: String, CaseIterable {
        case no, onFailure = "on-failure", always, unlessStopped = "unless-stopped"

        var title: String {
            switch self {
            case .no: "Never"
            case .onFailure: "On Failure"
            case .always: "Always"
            case .unlessStopped: "Unless Stopped"
            }
        }
    }

    private var reference: String { image.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var containerName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nanoCPUs: Int64? {
        if cpuCount.trimmed.isEmpty { return 0 }
        guard let count = Int64(cpuCount.trimmed), (1...Int64(Int32.max)).contains(count) else { return nil }
        return count * 1_000_000_000
    }

    private var memoryBytes: Int64? {
        if memoryMiB.trimmed.isEmpty { return 0 }
        guard let mib = Int64(memoryMiB.trimmed), (64...Int64.max / 1_048_576).contains(mib) else { return nil }
        return mib * 1_048_576
    }

    private var problem: String? {
        if nanoCPUs == nil { return "Enter a positive whole number of vCPUs." }
        if memoryBytes == nil { return "Enter a memory size of at least 64 MiB." }
        if environment.contains(where: { $0.assignment == nil }) {
            return "Enter an environment variable name without spaces or an equals sign."
        }
        if ports.contains(where: { $0.value == nil }) { return "Enter a container port from 1 to 65535 and a valid host port, or leave the host port blank." }
        if mounts.contains(where: { $0.value == nil }) { return "Mounts need an absolute container path. Bind mounts also need an absolute Mac path." }
        if !workingDirectory.trimmed.isEmpty, !workingDirectory.trimmed.hasPrefix("/") { return "Enter an absolute working directory." }
        if Self.arguments(command) == nil || Self.arguments(entrypoint) == nil { return "Close all quotes and complete escapes in Command and Entrypoint." }
        return nil
    }

    var body: some View {
        AppDialog(
            title: "New Container", symbol: "shippingbox",
            primaryTitle: start ? "Run" : "Create",
            canConfirm: model.canModifyResources && !reference.isEmpty && problem == nil,
            onConfirm: create
        ) {
            AppDialogForm {
                AppDialogSection {
                    AppDialogField(title: "Image", detail: "Pulls the image if it isn’t available locally.") {
                        TextField("Image", text: $image, prompt: Text("nginx:latest"))
                            .focused($focusImage)
                    }
                    AppDialogField(title: "Platform") {
                        AppDialogPicker(title: "Platform", selectedTitle: platform.isEmpty ? "Auto" : platform, selection: $platform) {
                            Text("Auto").tag("")
                            Text("linux/arm64").tag("linux/arm64")
                            Text("linux/amd64").tag("linux/amd64")
                        }
                    }
                }
                AppDialogSection {
                    AppDialogField(title: "Name") {
                        TextField("Name", text: $name, prompt: Text("Automatic"))
                    }
                    AppDialogField(title: "Start After Creation") {
                        Toggle("Start After Creation", isOn: $start).toggleStyle(.switch).labelsHidden()
                    }
                    AppDialogField(title: "Remove After Stop", detail: "Automatically deletes the container when it stops.") {
                        Toggle("Remove After Stop", isOn: $autoRemove).toggleStyle(.switch).labelsHidden()
                    }
                    AppDialogField(title: "Restart Policy", detail: autoRemove ? "Unavailable with Remove After Stop." : nil) {
                        AppDialogPicker(title: "Restart Policy", selectedTitle: restart.title, selection: $restart) {
                            ForEach(RestartPolicy.allCases, id: \.self) { policy in
                                Text(policy.title).tag(policy)
                            }
                        }
                        .disabled(autoRemove)
                    }
                }
                DisclosureGroup("Environment Variables", isExpanded: $showsEnvironment) { environmentFields }
                DisclosureGroup("Ports", isExpanded: $showsPorts) { portFields }
                DisclosureGroup("Mounts", isExpanded: $showsMounts) { mountFields }
                DisclosureGroup("Command and Startup", isExpanded: $showsProcess) { processFields }
                DisclosureGroup("Resources", isExpanded: $showsResources) {
                    AppDialogSection {
                        AppDialogField(title: "vCPUs", detail: "Virtual CPU count for this container.") {
                            TextField("vCPUs", text: $cpuCount, prompt: Text("Daemon default"))
                        }
                        AppDialogField(title: "Memory (MiB)", detail: "MicroVM memory. Minimum 64 MiB.") {
                            TextField("Memory in MiB", text: $memoryMiB, prompt: Text("Daemon default"))
                        }
                    }
                    .padding(.top, 5)
                }
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .onChange(of: autoRemove) { _, enabled in if enabled { restart = .no } }
        .defaultFocus($focusImage, true)
    }

    private var environmentFields: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(environment) { row in
                let variable = $environment.draftBinding(for: row)
                HStack(spacing: 6) {
                    TextField("Variable Name", text: variable.key, prompt: Text("Name"))
                    TextField("Variable Value", text: variable.value, prompt: Text("Value"))
                    removeButton("Environment Variable") { environment.removeAll { $0.id == row.id } }
                }
                .textFieldStyle(.roundedBorder)
            }
            Button("Add Variable", systemImage: "plus") { environment.append(.init()) }
        }
        .padding(.top, 5)
    }

    private var portFields: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(ports) { row in
                let port = $ports.draftBinding(for: row)
                AppDialogSection {
                    HStack(spacing: 6) {
                        TextField("Host Port", text: port.host, prompt: Text("Host port")).help("Leave blank to assign a port automatically.")
                        TextField("Container Port", text: port.container, prompt: Text("Container port"))
                        AppDialogPicker(title: "Protocol", selectedTitle: row.protocolName.uppercased(), selection: port.protocolName) {
                            Text("TCP").tag("tcp")
                            Text("UDP").tag("udp")
                        }
                        removeButton("Port Mapping") { ports.removeAll { $0.id == row.id } }
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(8)
                    AppDialogField(title: "Host Address", detail: "Defaults to this Mac only.") {
                        TextField("Host Address", text: port.hostIP, prompt: Text("All interfaces"))
                    }
                }
            }
            Button("Add Port Mapping", systemImage: "plus") { ports.append(.init()) }
        }
        .padding(.top, 5)
    }

    private var mountFields: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(mounts) { row in
                let mount = $mounts.draftBinding(for: row)
                AppDialogSection {
                    HStack {
                        AppDialogPicker(title: "Mount Type", selectedTitle: row.type == "bind" ? "Bind Mount" : "Volume", selection: mount.type) {
                            Text("Volume").tag("volume")
                            Text("Bind Mount").tag("bind")
                        }
                        Spacer()
                        removeButton("Mount") { mounts.removeAll { $0.id == row.id } }
                    }
                    .padding(8)
                    AppDialogField(title: row.type == "bind" ? "Mac Path" : "Volume Name") {
                        TextField("Mount Source", text: mount.source, prompt: Text(row.type == "bind" ? "/Users/…" : "Anonymous"))
                    }
                    AppDialogField(title: "Container Path") {
                        TextField("Container Path", text: mount.target, prompt: Text("/data"))
                    }
                    AppDialogField(title: "Read Only") {
                        Toggle("Read Only", isOn: mount.readOnly).toggleStyle(.switch).labelsHidden()
                    }
                }
            }
            Button("Add Mount", systemImage: "plus") { mounts.append(.init()) }
        }
        .padding(.top, 5)
    }

    private var processFields: some View {
        AppDialogSection {
            AppDialogField(title: "Command", detail: "Quote arguments that contain spaces.") {
                TextField("Command", text: $command, prompt: Text("Image default"))
            }
            AppDialogField(title: "Entrypoint") {
                TextField("Entrypoint", text: $entrypoint, prompt: Text("Image default"))
            }
            AppDialogField(title: "Working Directory") {
                TextField("Working Directory", text: $workingDirectory, prompt: Text("Image default"))
            }
        }
        .padding(.top, 5)
    }

    private func removeButton(_ item: String, action: @escaping () -> Void) -> some View {
        Button("Remove \(item)", systemImage: "minus.circle", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Remove \(item)")
    }

    /// Split quoted arguments without invoking a shell or expanding substitutions.
    static func arguments(_ input: String) -> [String]? {
        var words: [String] = []
        var word = ""
        var quote: Character?
        var escaping = false
        var started = false
        for char in input {
            if escaping {
                word.append(char)
                escaping = false
            } else if char == "\\" && quote != "'" {
                escaping = true
                started = true
            } else if let open = quote {
                if char == open { quote = nil } else { word.append(char) }
            } else if char == "'" || char == "\"" {
                quote = char
                started = true
            } else if char.isWhitespace {
                if started { words.append(word); word = ""; started = false }
            } else {
                word.append(char)
                started = true
            }
        }
        guard quote == nil, !escaping else { return nil }
        if started { words.append(word) }
        return words
    }

    private func create() {
        guard problem == nil else { return }
        let command = Self.arguments(command) ?? []
        let entrypoint = Self.arguments(entrypoint) ?? []
        model.createContainer(.init(
            image: reference,
            platform: platform.isEmpty ? nil : platform,
            name: containerName.isEmpty ? nil : containerName,
            autoRemove: autoRemove,
            restartPolicy: autoRemove ? RestartPolicy.no.rawValue : restart.rawValue,
            start: start,
            environment: environment.compactMap(\.assignment),
            ports: ports.compactMap(\.value),
            mounts: mounts.compactMap(\.value),
            command: command.isEmpty ? nil : command,
            entrypoint: entrypoint.isEmpty ? nil : entrypoint,
            workingDirectory: workingDirectory.trimmed.isEmpty ? nil : workingDirectory.trimmed,
            nanoCPUs: nanoCPUs ?? 0,
            memoryBytes: memoryBytes ?? 0
        ))
    }
}

extension Binding {
    /// Native text fields can finish editing after SwiftUI removes the row.
    func draftBinding<Row: Identifiable>(for row: Row) -> Binding<Row> where Value == [Row] {
        Binding<Row>(
            get: { wrappedValue.first { $0.id == row.id } ?? row },
            set: { updated in
                guard let index = wrappedValue.firstIndex(where: { $0.id == row.id }) else { return }
                wrappedValue[index] = updated
            }
        )
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
