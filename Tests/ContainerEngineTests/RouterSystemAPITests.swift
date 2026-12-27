import Foundation
import Testing
@testable import ContainerEngine
@testable import DockerAPIAdapter

struct RouterSystemAPITests {
    @Test func infoAndDiskUsage() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "alpine")
            _ = try await RouterTestSupport.createContainer(router, name: "web")
            _ = await router.handle(
                try RouterTestSupport.request("POST", "/volumes/create", body: ["Name": "data"])
            )

            let info = await router.handle(try RouterTestSupport.request("GET", "/info"))
            #expect(info.status == 200)
            let body = try RouterTestSupport.jsonObject(info)
            #expect(body["BuilderVersion"] as? String == "2")
            // Runtime platform (the Linux guest), not the Mac host.
            #expect(body["OSType"] as? String == "linux")
            #expect(body["Architecture"] as? String == "aarch64")
            #expect((body["Images"] as? NSNumber)?.intValue ?? 0 >= 1)
            #expect((body["Containers"] as? NSNumber)?.intValue ?? 0 >= 1)

            let df = await router.handle(try RouterTestSupport.request("GET", "/system/df"))
            #expect(df.status == 200)
            let usage = try RouterTestSupport.jsonObject(df)
            #expect(((usage["Images"] as? [Any])?.isEmpty) == false)
            #expect(((usage["Containers"] as? [Any])?.isEmpty) == false)
            #expect(((usage["Volumes"] as? [Any])?.isEmpty) == false)

            let storage = await router.handle(try RouterTestSupport.request("GET", "/macker/storage"))
            #expect(storage.status == 200)
            let storageBody = try RouterTestSupport.jsonObject(storage)
            let storePath = storageBody["storePath"] as? String
            #expect(storePath?.hasPrefix("/") == true)
            #expect(!(storePath ?? "").isEmpty)
            // Capacity may be nil only if the volume cannot be confirmed; when present it must be positive.
            if let total = storageBody["totalCapacity"] as? NSNumber {
                #expect(total.int64Value > 0)
            }
            if let available = storageBody["availableCapacity"] as? NSNumber {
                #expect(available.int64Value >= 0)
            }
            #expect(storageBody["storeAllocatedBytes"] == nil)
            let breakdown = await router.handle(try RouterTestSupport.request("GET", "/macker/storage", query: ["usage": "1"]))
            #expect(breakdown.status == 200)
            let sizes = try RouterTestSupport.jsonObject(breakdown)
            let allocated = try #require(sizes["storeAllocatedBytes"] as? Int64)
            let imageCache = try #require(sizes["imageCacheAllocatedBytes"] as? Int64)
            #expect(imageCache > 0)
            #expect(allocated >= imageCache)
        }
    }

    @Test func allocatedUsageCountsSparseBlocksAndSkipsSymlinksAndHardLinkDuplicates() throws {
        try TemporaryDirectory.with("macker-storage-breakdown") { work in
            let store = work.appendingPathComponent("store")
            let cache = store.appendingPathComponent("content")
            let manager = FileManager.default
            try manager.createDirectory(at: cache, withIntermediateDirectories: true)
            let data = cache.appendingPathComponent("data")
            try Data(repeating: 64, count: 128 * 1024).write(to: data)
            let baseline = try #require(EngineManager.storeAllocatedUsage(store))
            let sparse = store.appendingPathComponent("sparse")
            try Data().write(to: sparse)
            let handle = try FileHandle(forWritingTo: sparse)
            try handle.truncate(atOffset: 512 * 1024 * 1024)
            try handle.close()
            try manager.linkItem(at: data, to: cache.appendingPathComponent("hard-link"))
            let outside = work.appendingPathComponent("external")
            try Data(repeating: 92, count: 256 * 1024).write(to: outside)
            try manager.createSymbolicLink(at: store.appendingPathComponent("symbolic-link"), withDestinationURL: outside)
            let usage = try #require(EngineManager.storeAllocatedUsage(store))
            #expect(usage.imageCache == baseline.imageCache)
            #expect(usage.total == baseline.total)
        }
    }

    @Test func mackerStatusReportsIdleAndClearsAfterBuildFailure() async throws {
        try await withRouter { router, _ in
            let statusRequest = try RouterTestSupport.request("GET", "/macker/status")
            let idle = await router.handle(statusRequest)
            #expect(idle.status == 200)
            #expect(try RouterTestSupport.jsonObject(idle)["runningContainers"] as? Int == 0)
            #expect(try RouterTestSupport.jsonObject(idle)["activeBuilds"] as? Int == 0)

            try await TemporaryDirectory.with("macker-build-status") { work in
                let archive = try pack(hello: "invalid Dockerfile", in: work, file: "Dockerfile")
                let response = await router.handle(try RouterTestSupport.request("POST", "/build", bodyFile: archive))
                guard case .stream(let body) = response.body else {
                    Issue.record("expected build progress stream")
                    return
                }
                var output = ""
                for await var chunk in body.chunks {
                    output += chunk.readString(length: chunk.readableBytes) ?? ""
                }
                #expect(output.contains("\"error\""))
            }

            let after = await router.handle(statusRequest)
            #expect(try RouterTestSupport.jsonObject(after)["activeBuilds"] as? Int == 0)
        }
    }

    @Test func authRequiresBody() async throws {
        try await withRouter { router, _ in
            let empty = await router.handle(try RouterTestSupport.request("POST", "/auth"))
            #expect(empty.status == 400)
            #expect(
                try RouterTestSupport.jsonObject(empty)["message"] as? String == "username and password required"
            )
        }
    }
}
