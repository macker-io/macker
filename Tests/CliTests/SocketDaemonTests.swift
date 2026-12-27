import Foundation
import Logging
import MackerTransport
import Testing
@testable import CliCore
@testable import ContainerEngine
@testable import DockerAPIAdapter

struct SocketDaemonTests {
    @Test func settingsUseNewDaemonRoutesOverUnixSocket() async throws {
        try await withSocketServer { socket, _ in
            let info = try daemonRequest("GET", "/info", socket: socket)
            let storage = try daemonRequest("GET", "/macker/storage", socket: socket)
            #expect(storage.statusCode == 200)
            let disk = try jsonObject(storage.body)
            #expect(disk["storePath"] as? String == (try jsonObject(info.body)["DockerRootDir"] as? String))
            #expect((disk["totalCapacity"] as? Int64 ?? 0) > 0)
            #expect((disk["availableCapacity"] as? Int64 ?? -1) >= 0)

            let path = "/macker/network/default-bridge"
            let fetch = try daemonRequest("GET", path, socket: socket)
            #expect(fetch.statusCode == 200)
            #expect(try jsonObject(fetch.body)["subnet"] as? String == "172.17.0.0/16")
            // Verify /version and write on one connection, as the desktop client does.
            var reader = try HTTPReader(socketPath: socket, timeoutSeconds: 3)
            defer { reader.close() }
            try reader.send(method: "GET", path: "/version", body: nil, closeConnection: false)
            let versionHead = try reader.readHead()
            let version = try jsonObject(reader.readBody(status: versionHead.statusCode, headers: versionHead.headers))
            #expect((version["Platform"] as? [String: String])?["Name"] == "macker")
            try reader.send(method: "PUT", path: path, body: JSONEncoder().encode(["subnet": "172.28.141.0/30"]))
            let save = try reader.readHead()
            #expect(save.statusCode == 200)
            let saved = try jsonObject(reader.readBody(status: save.statusCode, headers: save.headers))
            #expect(saved["pendingSubnet"] as? String == "172.28.141.0/30")
            let cancel = try daemonRequest("DELETE", path + "/pending", socket: socket)
            #expect(cancel.statusCode == 200)
            #expect(try jsonObject(cancel.body)["pendingSubnet"] == nil)
        }
    }

    @Test func unixSocketServesPingCreateAndQuery() async throws {
        try await withSocketServer { socket, engine in
            try await importAlpine(engine)

            let ping = try daemonRequest("GET", "/v1.41/_ping", socket: socket)
            #expect(ping.statusCode == 200)
            #expect(String(data: ping.body, encoding: .utf8) == "OK")

            let head = try daemonRequest("HEAD", "/_ping", socket: socket)
            #expect(head.statusCode == 200)
            #expect(head.body.isEmpty)

            let created = try daemonRequest(
                "POST",
                "/v1.41/containers/create?name=web",
                socket: socket,
                json: ["Image": "alpine:latest"]
            )
            #expect(created.statusCode == 201)
            #expect((try jsonObject(created.body)["Id"] as? String)?.count == 64)

            let listed = try daemonRequest("GET", "/v1.41/containers/json?all=1", socket: socket)
            #expect(listed.statusCode == 200)
            let names = try jsonArray(listed.body).compactMap { $0["Names"] as? [String] }
            #expect(names.contains(["/web"]))

            let volume = try daemonRequest(
                "POST",
                "/v1.41/volumes/create",
                socket: socket,
                json: ["Name": "data"]
            )
            #expect(volume.statusCode == 201)
            #expect(try jsonObject(volume.body)["Name"] as? String == "data")
        }
    }

    @Test func resourceNamesMatchDockerCreateConventions() async throws {
        #expect(throws: (any Error).self) { _ = try NetworkCreate.parse([]) }
        try await withSocketServer { socket, engine in
            try await importAlpine(engine)
            for _ in 0..<2 {
                let created = try daemonRequest("POST", "/v1.41/containers/create", socket: socket, json: ["Image": "alpine:latest"])
                #expect(created.statusCode == 201)
            }
            let listed = try daemonRequest("GET", "/v1.41/containers/json?all=1", socket: socket)
            let names = try jsonArray(listed.body).compactMap { ($0["Names"] as? [String])?.first }
            #expect(Set(names).count == 2)
            #expect(names.allSatisfy { $0.range(of: #"^/[a-z]+_[a-z]+[0-9]?$"#, options: .regularExpression) != nil })

            for body in [[:], ["Name": " "]] {
                let rejected = try daemonRequest("POST", "/v1.41/networks/create", socket: socket, json: body)
                #expect(rejected.statusCode == 400)
                #expect(try jsonObject(rejected.body)["message"] as? String == "invalid name: name is empty")
            }
        }
    }

    @Test func negotiatedAPIHandlesCLICreateOnADualStackNetwork() async throws {
        try await withSocketServer { socket, engine in
            try await importAlpine(engine)
            let ping = try daemonRequest("HEAD", "/_ping", socket: socket)
            let version = try #require(ping.headers["api-version"])
            #expect(version == "1.44")
            let prefix = "/v\(version)"

            let args = DockerGlobalFlags.rewriteNetworkBooleans([
                "network", "create", "--ipv6", "--subnet", "172.29.0.0/16", "--subnet", "fd00:29::/64", "front",
            ])
            let network = try NetworkCreate.parse(Array(args.dropFirst(2)))
            let net = try UnixHTTPClient.request(
                method: "POST", path: prefix + "/networks/create", socketPath: socket, body: network.encodedBody()
            )
            try #require(net.statusCode == 201)

            let encoded = try Create.encodeRequest(ContainerCreateOptions.parse([
                "--name", "web", "-h", "frontend", "--network", "front",
                "--ip", "172.29.0.42", "--ip6", "fd00:29::42", "alpine:latest",
            ]), autoRemove: false)
            let created = try UnixHTTPClient.request(
                method: "POST", path: prefix + encoded.path, socketPath: socket, body: encoded.body
            )
            try #require(created.statusCode == 201)
            let inspected = try daemonRequest("GET", prefix + "/containers/web/json", socket: socket)
            let body = try jsonObject(inspected.body)
            #expect(try jsonObject(body["Config"])["Hostname"] as? String == "frontend")
            let networks = try jsonObject(try jsonObject(body["NetworkSettings"])["Networks"])
            #expect(networks.keys.sorted() == ["front"])
            let endpoint = try jsonObject(networks["front"])
            #expect(endpoint["IPAddress"] as? String == "172.29.0.42")
            #expect(endpoint["GlobalIPv6Address"] as? String == "fd00:29::42")
        }
    }

    @Test func cliCreateWithAnonymousVolumeFlagCreatesAnonymousVolumeMount() async throws {
        try await withSocketServer { socket, engine in
            try await importAlpine(engine)
            let encoded = try Create.encodeRequest(
                ContainerCreateOptions.parse(["--name", "anon-vol", "-v", "/cache", "alpine:latest"]),
                autoRemove: false
            )
            let created = try UnixHTTPClient.request(
                method: "POST", path: "/v1.44" + encoded.path, socketPath: socket, body: encoded.body
            )
            try #require(created.statusCode == 201)
            let inspected = try await engine.inspectContainer("anon-vol")
            #expect(inspected.container.mounts.count == 1)
            let mount = try #require(inspected.container.mounts.first)
            #expect(mount.type == "volume")
            #expect(mount.destination == "/cache")
            #expect(mount.anonymous == true)
            #expect(mount.rw == true)
            #expect(!mount.name.isEmpty)
        }
    }

    /// `docker run` blocks on the `wait` response header before it calls `start`; the
    /// header must reach the client while the body is still pending.
    @Test func waitHeaderIsFlushedBeforeTheContainerExits() async throws {
        try await withSocketServer { socket, engine in
            try await importAlpine(engine)
            let created = try daemonRequest("POST", "/containers/create?name=w", socket: socket, json: ["Image": "alpine:latest"])
            #expect(created.statusCode == 201)

            let fd = try connectUnix(socket)
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let request = "POST /v1.44/containers/w/wait?condition=next-exit HTTP/1.1\r\nHost: d\r\nContent-Length: 0\r\n\r\n"
            _ = request.withCString { write(fd, $0, strlen($0)) }
            var head = Data()
            var byte = [UInt8](repeating: 0, count: 1024)
            while !String(decoding: head, as: UTF8.self).contains("\r\n\r\n") {
                let n = read(fd, &byte, byte.count)
                guard n > 0 else { break }
                head.append(contentsOf: byte.prefix(n))
            }
            let text = String(decoding: head, as: UTF8.self)
            #expect(text.hasPrefix("HTTP/1.1 200"))
            #expect(!text.contains("StatusCode"))

            let removed = try daemonRequest("DELETE", "/containers/w", socket: socket)
            #expect(removed.statusCode == 204)
            var rest = Data()
            while !String(decoding: rest, as: UTF8.self).contains("StatusCode") {
                let n = read(fd, &byte, byte.count)
                guard n > 0 else { break }
                rest.append(contentsOf: byte.prefix(n))
            }
            #expect(String(decoding: rest, as: UTF8.self).contains(#"{"StatusCode":0}"#))
        }
    }

    @Test func eventsStreamDeliversChangesAndUnsubscribesOnDisconnect() async throws {
        struct ReceivedEvent: Error {}

        try await withSocketServer { socket, _ in
            func listenerCount() throws -> Int? {
                try jsonObject(daemonRequest("GET", "/info", socket: socket).body)["NEventsListener"] as? Int
            }

            do {
                var reader = try HTTPReader(socketPath: socket, timeoutSeconds: 3)
                defer { reader.close() }
                try reader.send(method: "GET", path: "/version", body: nil, closeConnection: false)
                let version = try reader.readHead()
                _ = try reader.readBody(status: version.statusCode, headers: version.headers)
                try reader.send(method: "GET", path: "/v1.41/events", body: nil)
                let head = try reader.readHead()
                try #require(head.statusCode == 200)
                #expect(try listenerCount() == 1)

                let created = try daemonRequest("POST", "/volumes/create", socket: socket, json: ["Name": "events-data"])
                try #require(created.statusCode == 201)
                var data = Data()
                do {
                    try reader.readBodyStreaming(status: head.statusCode, headers: head.headers) { chunk in
                        data.append(chunk)
                        if data.contains(0x0a) { throw ReceivedEvent() }
                    }
                    Issue.record("event stream ended before delivering a volume event")
                } catch is ReceivedEvent {
                    let event = try jsonObject(data)
                    #expect(event["Type"] as? String == "volume")
                    #expect(event["Action"] as? String == "create")
                }
            }

            // Closing an idle connection must remove the listener without another event.
            let deadline = ContinuousClock.now + .seconds(3)
            while try listenerCount() != 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(try listenerCount() == 0)
        }
    }

    @Test func repeatedRequestsDoNotLeakFileDescriptors() async throws {
        try await withSocketServer { socket, _ in
            // Warm up event loop threads and initial fds.
            _ = try daemonRequest("GET", "/_ping", socket: socket)
            try await Task.sleep(nanoseconds: 50_000_000)
            let baseline = openFDCount()

            for _ in 0..<60 {
                let response = try daemonRequest("GET", "/_ping", socket: socket)
                #expect(response.statusCode == 200)
            }

            // Also verify keep-alive connections close when the peer drops under allowRemoteHalfClosure.
            for _ in 0..<60 {
                let fd = try connectUnix(socket)
                let request = "GET /_ping HTTP/1.1\r\nHost: localhost\r\n\r\n"
                _ = request.withCString { write(fd, $0, strlen($0)) }
                var buf = [UInt8](repeating: 0, count: 256)
                _ = read(fd, &buf, buf.count)
                close(fd)
            }

            try await Task.sleep(nanoseconds: 100_000_000)
            let after = openFDCount()
            #expect(after - baseline < 20)
        }
    }
}

private func openFDCount() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
}

private func connectUnix(_ path: String) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        _ = path.withCString { strncpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), $0, raw.count - 1) }
    }
    let ok = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard ok == 0 else {
        close(fd)
        throw EngineError.runtimeUnavailable("connect \(path) failed")
    }
    return fd
}

private func daemonRequest(
    _ method: String,
    _ path: String,
    socket: String,
    json: [String: Any]? = nil
) throws -> UnixHTTPClient.Response {
    try UnixHTTPClient.request(
        method: method,
        path: path,
        socketPath: socket,
        body: json.map { try JSONSerialization.data(withJSONObject: $0) },
        contentType: "application/json"
    )
}

private func withSocketServer(_ body: (String, EngineManager) async throws -> Void) async throws {
    try await TemporaryDirectory.with("macker-socket-daemon") { dir in
        // sockaddr_un on macOS is 104 bytes; the temp store path is too long for the socket.
        let socket = FileManager.default.temporaryDirectory
            .appendingPathComponent("mks-\(UUID().uuidString.prefix(8)).sock").path
        defer { try? FileManager.default.removeItem(atPath: socket) }
        let engine = try EngineManager(storePath: dir)
        var logger = Logger(label: "io.macker.test")
        logger.logLevel = .error
        let server = SocketServer(socketPath: socket, engine: engine, logger: logger)
        let task = Task { try await server.start() }
        let result: Result<Void, Error>
        do {
            try await waitForSocket(socket)
            try await body(socket, engine)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await server.stop()
        _ = await task.result
        try result.get()
    }
}

private func waitForSocket(_ path: String) async throws {
    for _ in 0..<100 {
        if FileManager.default.fileExists(atPath: path) { return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw EngineError.runtimeUnavailable("socket did not appear: \(path)")
}

private func importAlpine(_ engine: EngineManager) async throws {
    try await TemporaryDirectory.with("macker-sock-import") { work in
        let root = work.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("sock\n".utf8).write(to: root.appendingPathComponent("hello.txt"))
        let tar = work.appendingPathComponent("rootfs.tar")
        try TarArchive.createContents(of: root, into: tar)
        for try await _ in await engine.importImage(
            spec: EngineImportSpec(source: "-", repo: "alpine", tag: "latest"),
            archive: tar
        ) {}
    }
}
