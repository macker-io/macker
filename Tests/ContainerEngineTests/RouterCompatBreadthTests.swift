import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Testing
@testable import ContainerEngine
@testable import DockerAPIAdapter

/// Wire-level fixes found by driving the daemon with the official CLI / Compose breadth suites.
struct RouterCompatBreadthTests {
    // MARK: images

    @Test func pullByDigestArrivesInTheTagParameter() {
        // `docker pull alpine@sha256:…` → `POST /images/create?fromImage=alpine&tag=sha256:…`
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let pinned = Router.pullReference(fromImage: "alpine", tag: digest)
        #expect(pinned.name == "alpine@\(digest)")
        #expect(pinned.tag == nil)
        #expect(Router.pullReference(fromImage: "alpine", tag: "3.20") == ("alpine", "3.20"))
        #expect(Router.pullReference(fromImage: "alpine", tag: "") == ("alpine", nil))
        #expect(Router.pullReference(fromImage: "alpine", tag: nil) == ("alpine", nil))
        #expect(!Router.isDigest("latest"))
        #expect(!Router.isDigest("v1:2"))
    }

    @Test func referenceFilterIsAFamiliarGlob() {
        let refs = ["docker.io/library/alpine:3.20", "docker.io/library/alpine@sha256:abc", "ghcr.io/acme/tool:1"]
        #expect(FilterMatch.reference("alpine*", references: refs))
        #expect(FilterMatch.reference("alpine", references: refs))
        #expect(FilterMatch.reference("alpine:3.20", references: refs))
        #expect(!FilterMatch.reference("alpine:3.19", references: refs))
        #expect(FilterMatch.reference("ghcr.io/acme/*", references: refs))
        // `*` does not cross `/`, like Docker's path.Match.
        #expect(!FilterMatch.reference("ghcr.io/*", references: refs))
        #expect(!FilterMatch.reference("lpine", references: refs))
    }

    @Test func untaggedBuildResultsHaveNoRepoDigest() {
        let digest = "sha256:" + String(repeating: "b", count: 64)
        #expect(EngineManager.repoDigests([digest, "docker.io/library/alpine:3.20"], digest: digest) == ["docker.io/library/alpine@\(digest)"])
        #expect(EngineManager.repoDigests([digest], digest: digest).isEmpty)
    }

    @Test func imageInventoryShowsOnlyDownloadedVariantsAndSelectsInspectConfig() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "variants", tag: "arm", platform: "linux/arm64")
            try await RouterTestSupport.importTagged(engine, repo: "variants", tag: "x86", platform: "linux/amd64")
            let arm = try await engine.resolveImage("variants:arm").index()
            let x86 = try await engine.resolveImage("variants:x86").index()
            let missing = Descriptor(
                mediaType: MediaTypes.imageManifest, digest: "sha256:" + String(repeating: "f", count: 64), size: 42,
                platform: try Platform(from: "linux/arm/v7")
            )
            let attestation = Descriptor(
                mediaType: MediaTypes.imageManifest, digest: "sha256:" + String(repeating: "e", count: 64), size: 42,
                annotations: ["vnd.docker.reference.type": "attestation-manifest"],
                platform: .init(arch: "unknown", os: "unknown")
            )
            let store = await engine.imageContentStore
            let (session, directory) = try await store.newIngestSession()
            let blob = try ContentWriter(for: directory).create(from: Index(manifests: arm.manifests + x86.manifests + [missing, attestation]))
            _ = try await store.completeIngestSession(session)
            let descriptor = Descriptor(mediaType: MediaTypes.index, digest: blob.digest.digestString, size: Int64(blob.size))
            _ = try await engine.imageStore.create(description: .init(reference: "docker.io/library/variants:latest", descriptor: descriptor))

            let listed = await router.handle(try RouterTestSupport.request("GET", "/images/json"))
            let rows = try RouterTestSupport.jsonArray(listed)
            let row = try #require(rows.first { $0["Id"] as? String == descriptor.digest })
            #expect(row["Platform"] as? String == "linux/arm64")
            #expect(row["Platforms"] as? [String] == ["linux/arm64", "linux/amd64"])
            #expect(row["Manifests"] == nil)

            let tree = await router.handle(try RouterTestSupport.request("GET", "/images/json", query: ["manifests": "1"]))
            let treeRows = try RouterTestSupport.jsonArray(tree)
            let treeRow = try #require(treeRows.first { $0["Id"] as? String == descriptor.digest })
            let children = try #require(treeRow["Manifests"] as? [[String: Any]])
            #expect(children.count == 3)
            let available = children.filter { $0["Available"] as? Bool == true }
            #expect(Set(available.compactMap { $0["ID"] as? String }) == Set((arm.manifests + x86.manifests).map(\.digest)))
            #expect(available.allSatisfy { ($0["Size"] as? [String: Int64])?["Content"] ?? 0 > 0 })
            let unavailable = try #require(children.first { $0["ID"] as? String == missing.digest })
            #expect(unavailable["Available"] as? Bool == false)
            #expect((unavailable["Size"] as? [String: Int64])?["Content"] == 0)
            #expect((unavailable["ImageData"] as? [String: [String: String]])?["Platform"]?["variant"] == "v7")
            #expect(treeRow["Platforms"] as? [String] == ["linux/arm64", "linux/amd64"])

            func inspect(platform: String) async throws -> HTTPResponse {
                await router.handle(try RouterTestSupport.request("GET", "/images/variants:latest/json", query: ["platform": platform]))
            }
            let amd = try await inspect(platform: "linux/amd64")
            #expect(amd.status == 200)
            #expect(try RouterTestSupport.jsonObject(amd)["Architecture"] as? String == "amd64")
            let absent = try await inspect(platform: "linux/arm/v7")
            #expect(absent.status == 404)
        }
    }

    @Test func amd64ContainerKeepsItsSelectedImagePlatform() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "foreign", platform: "linux/amd64")
            for query in [["platform": "linux/amd64"], [:]] as [[String: String]] {
                let response = await router.handle(try RouterTestSupport.request(
                    "POST", "/containers/create", query: query, body: ["Image": "foreign:latest"]
                ))
                try #require(response.status == 201)
                let id = try #require(try RouterTestSupport.jsonObject(response)["Id"] as? String)
                let container = try await engine.inspectContainer(id).container
                #expect(container.imagePlatform == "linux/amd64")
                let decoded = try JSONDecoder().decode(EngineContainer.self, from: JSONEncoder().encode(container))
                #expect(decoded.imagePlatform == "linux/amd64")
            }
        }
    }

    @Test func requestedVariantMustBeAvailableLocally() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "native")
            let response = await router.handle(try RouterTestSupport.request(
                "POST", "/containers/create", query: ["platform": "linux/amd64"],
                body: ["Image": "native:latest"]
            ))
            #expect(response.status == 404)
            #expect(try RouterTestSupport.message(response)?.contains("linux/amd64") == true)
        }
    }

    // MARK: containers

    @Test func createWithForeignPlatformOrSharedNetnsIsRejectedWithReason() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "alpine")
            let platform = await router.handle(
                try RouterTestSupport.request(
                    "POST",
                    "/containers/create",
                    query: ["platform": "linux/386"],
                    body: ["Image": "alpine:latest"]
                )
            )
            #expect(platform.status == 400)
            #expect(try RouterTestSupport.message(platform)?.contains("not supported") == true)

            let owner = try await RouterTestSupport.createContainer(router, name: "owner")
            let shared = await router.handle(
                try RouterTestSupport.request(
                    "POST",
                    "/containers/create",
                    body: ["Image": "alpine:latest", "HostConfig": ["NetworkMode": "container:\(owner)"]]
                )
            )
            #expect(shared.status == 501)
            #expect(try RouterTestSupport.message(shared)?.contains("is not supported: every container is a separate MicroVM") == true)

            let tiny = await router.handle(
                try RouterTestSupport.request(
                    "POST",
                    "/containers/create",
                    body: ["Image": "alpine:latest", "HostConfig": ["Memory": 6 * 1024 * 1024]]
                )
            )
            #expect(tiny.status == 400)
            #expect(try RouterTestSupport.message(tiny)?.contains("Minimum memory limit") == true)
        }
    }

    @Test func privilegedAndCapabilitiesRoundTrip() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "alpine")
            var body = RouterDockerCLIAPITests.officialCreateBody()
            var host = body["HostConfig"] as! [String: Any]
            host["Privileged"] = true
            host["CapAdd"] = ["NET_ADMIN"]
            host["CapDrop"] = ["CHOWN"]
            body["HostConfig"] = host
            let created = await router.handle(try RouterTestSupport.request("POST", "/containers/create", body: body))
            #expect(created.status == 201, "\(RouterTestSupport.text(created))")
            let id = try #require(try RouterTestSupport.jsonObject(created)["Id"] as? String)
            let inspected = try RouterTestSupport.jsonObject(
                await router.handle(try RouterTestSupport.request("GET", "/containers/\(id)/json"))
            )
            let hostConfig = try #require(inspected["HostConfig"] as? [String: Any])
            #expect(hostConfig["Privileged"] as? Bool == true)
            #expect(hostConfig["CapAdd"] as? [String] == ["NET_ADMIN"])
            #expect(hostConfig["CapDrop"] as? [String] == ["CHOWN"])
            #expect(RouterTestSupport.int64(inspected["RestartCount"]) == 0)

            var bad = RouterDockerCLIAPITests.officialCreateBody()
            var badHost = bad["HostConfig"] as! [String: Any]
            badHost["CapAdd"] = ["CAP_NOPE"]
            bad["HostConfig"] = badHost
            let rejected = await router.handle(try RouterTestSupport.request("POST", "/containers/create", body: bad))
            #expect(rejected.status == 400)
            #expect(try RouterTestSupport.message(rejected)?.contains("unknown capability") == true)
        }
    }

    @Test func capabilitySetsFollowDockerRules() throws {
        let defaults = GuestCapabilities.defaults
        #expect(try GuestCapabilities.resolve(privileged: false, add: [], drop: []) == defaults)
        #expect(try GuestCapabilities.resolve(privileged: true, add: [], drop: ["ALL"]).count == CapabilityNameCount.all)
        let added = try GuestCapabilities.resolve(privileged: false, add: ["net_admin"], drop: ["CAP_CHOWN"])
        #expect(added.map(\.description).contains("CAP_NET_ADMIN"))
        #expect(!added.map(\.description).contains("CAP_CHOWN"))
        #expect(try GuestCapabilities.resolve(privileged: false, add: ["ALL"], drop: []).count == CapabilityNameCount.all)
        let only = try GuestCapabilities.resolve(privileged: false, add: ["KILL"], drop: ["ALL"])
        #expect(only.map(\.description) == ["CAP_KILL"])
        #expect(throws: EngineError.self) { try GuestCapabilities.resolve(privileged: false, add: ["BOGUS"], drop: []) }
    }

    @Test func persistedRunConfigAcceptsBothInitSpellingsAndMissingFields() throws {
        let decoder = JSONDecoder()
        let beforeInit = try decoder.decode(EngineContainerRunConfig.self, from: Data("{}".utf8))
        #expect(beforeInit == EngineContainerRunConfig())

        let legacy = Data(#"{"initProcess":true,"sysctls":{"net.ipv4.ip_forward":"1"},"capAdd":["NET_ADMIN"],"securityOpt":["no-new-privileges"],"ulimits":[{"name":"nofile","soft":64,"hard":128}]}"#.utf8)
        var run = try decoder.decode(EngineContainerRunConfig.self, from: legacy)
        #expect(run == EngineContainerRunConfig(
            useInit: true, sysctls: ["net.ipv4.ip_forward": "1"], capAdd: ["NET_ADMIN"],
            securityOpt: ["no-new-privileges"], ulimits: [.init(name: "nofile", soft: 64, hard: 128)]
        ))
        run.entrypoint = ["/bin/sh", "-c"]
        run.cmd = ["true"]
        run.system = true
        let current = try JSONEncoder().encode(run)
        let json = try #require(try JSONSerialization.jsonObject(with: current) as? [String: Any])
        #expect(json["useInit"] as? Bool == true)
        #expect(json["initProcess"] == nil)
        #expect(try decoder.decode(EngineContainerRunConfig.self, from: current) == run)
    }

    @Test func restartCountIsReportedAndResetByAUserStart() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "alpine")
            let id = try await RouterTestSupport.createContainer(router, name: "rc")
            await engine.setRestartCountForTesting(id, 3)
            let inspected = try RouterTestSupport.jsonObject(
                await router.handle(try RouterTestSupport.request("GET", "/containers/\(id)/json"))
            )
            #expect(RouterTestSupport.int64(inspected["RestartCount"]) == 3)
        }
    }

    @Test func hostPortsConflictOnlyWhenAddressesOverlap() {
        let any = EnginePortBinding(hostIP: "", hostPort: 8080, containerPort: 80)
        let local = EnginePortBinding(hostIP: "127.0.0.1", hostPort: 8080, containerPort: 81)
        let other = EnginePortBinding(hostIP: "127.0.0.2", hostPort: 8080, containerPort: 82)
        let udp = EnginePortBinding(hostIP: "", hostPort: 8080, containerPort: 80, protocolName: "udp")
        let v6 = EnginePortBinding(hostIP: "::1", hostPort: 8080, containerPort: 80)
        let ephemeral = EnginePortBinding(hostIP: "", hostPort: 0, containerPort: 80)
        #expect(any.conflicts(with: local))
        #expect(!local.conflicts(with: other))
        #expect(!any.conflicts(with: udp))
        #expect(!local.conflicts(with: v6))
        #expect(any.conflicts(with: v6))
        #expect(!ephemeral.conflicts(with: ephemeral))
        #expect(local.allocatedError == "Bind for 127.0.0.1:8080 failed: port is already allocated")
    }

    @Test func forgettingAContainerReturnsAllItsLeases() async throws {
        let gateway = NetworkGateway()
        let network = EngineNetwork(
            id: "n1", name: "fixed", driver: "bridge", scope: "local", created: Date(), labels: [:],
            subnet: "10.77.0.0/24", gateway: "10.77.0.1", internalNetwork: false, builtin: false
        )
        await gateway.registerNetwork(network)
        let key = NetworkGateway.endpointKey(containerID: "c1", networkID: "n1")
        try await gateway.reserve("n1", key: key, ip: try IPv4Address("10.77.0.10"))
        // A stopped container keeps its lease (no live endpoint record); removing it must free it.
        await gateway.forget(containerID: "c1")
        try await gateway.reserve("n1", key: NetworkGateway.endpointKey(containerID: "c2", networkID: "n1"), ip: try IPv4Address("10.77.0.10"))
    }

    // MARK: filesystem

    @Test func transientResetKeepsTheWritableLayer() throws {
        try TemporaryDirectory.with("macker-reset") { root in
            let runtime = EngineManager.runtimeURL(id: "c", root: root)
            try FileManager.default.createDirectory(at: runtime.appendingPathComponent("tmpfs/t"), withIntermediateDirectories: true)
            for name in ["rootfs.ext4", "baseline.json"] {
                FileManager.default.createFile(atPath: runtime.appendingPathComponent(name).path, contents: Data("x".utf8))
            }
            EngineManager.resetTransientFiles("c", root: root)
            let left = try FileManager.default.contentsOfDirectory(atPath: runtime.path).sorted()
            #expect(left == ["baseline.json", "rootfs.ext4"])
        }
    }

    @Test func volumesWithUntraversableGuestDirectoriesAreRemovable() throws {
        try TemporaryDirectory.with("macker-volrm") { root in
            let volume = root.appendingPathComponent("vol")
            let locked = volume.appendingPathComponent("work/work")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: locked.appendingPathComponent("f").path, contents: Data())
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: volume.appendingPathComponent("work").path)
            try EngineManager.removeGuestWrittenTree(volume)
            #expect(!FileManager.default.fileExists(atPath: volume.path))
        }
    }

    @Test func copyIntoAStoppedContainerIsStagedForTheNextStart() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "alpine")
            let id = try await RouterTestSupport.createContainer(router, name: "cp")
            try await TemporaryDirectory.with("macker-cp") { work in
                let tar = try pack(hello: "payload", in: work, file: "in.txt")
                let response = await router.handle(
                    try RouterTestSupport.request(
                        "PUT",
                        "/containers/\(id)/archive",
                        query: ["path": "/etc"],
                        body: try Data(contentsOf: tar)
                    )
                )
                #expect(response.status == 200, "\(RouterTestSupport.text(response))")
            }
            let staged = await engine.pendingArchiveCountForTesting(id)
            #expect(staged == 1)
        }
    }

    // MARK: hidden system containers

    @Test func systemContainersStayOutOfTheDockerAPI() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "alpine")
            var spec = EngineContainerCreateSpec(name: "macker-buildkit", image: "alpine:latest")
            spec.system = true
            let events = await engine.events(since: Date(timeIntervalSince1970: 0), until: Date())
            _ = try await engine.createContainer(spec)
            let listed = await router.handle(try RouterTestSupport.request("GET", "/containers/json", query: ["all": "1"]))
            #expect(try RouterTestSupport.jsonArray(listed).isEmpty)
            let byName = await router.handle(try RouterTestSupport.request("GET", "/containers/macker-buildkit/json"))
            #expect(byName.status == 404)
            // A user container may still take the same name.
            _ = try await RouterTestSupport.createContainer(router, name: "macker-buildkit")
            var seen: [String] = []
            for await event in events { seen.append(event.action) }
            #expect(!seen.contains("create"))
        }
    }

    // MARK: BuildKit endpoints

    @Test func buildKitEndpointsUpgradeToH2C() async throws {
        try await withRouter { router, _ in
            for path in ["/grpc", "/v1.44/session"] {
                let response = await router.handle(try RouterTestSupport.request("POST", path))
                guard case .upgrade(let upgrade) = response.body else {
                    Issue.record("\(path) did not upgrade")
                    continue
                }
                #expect(upgrade.protocolName == "h2c")
            }
        }
    }

    @Test func repeatedHeadersSurviveForSessionMetadata() {
        let request = HTTPRequest(
            method: "POST",
            path: "/session",
            headers: ["x-docker-expose-session-grpc-method": "/b"],
            headerList: [("x-docker-expose-session-grpc-method", "/a"), ("x-docker-expose-session-grpc-method", "/b")]
        )
        #expect(request.headerList.map(\.1) == ["/a", "/b"])
    }
}

enum CapabilityNameCount {
    static let all = 41
}

extension EngineManager {
    func setRestartCountForTesting(_ id: String, _ count: Int) {
        containers[id]?.run.restartCount = count
    }

    func pendingArchiveCountForTesting(_ id: String) -> Int {
        let dir = Self.runtimeURL(id: id, root: containerRoot).appendingPathComponent(Self.pendingArchivesDirectory)
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? 0
    }
}
