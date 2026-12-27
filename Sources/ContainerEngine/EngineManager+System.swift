import Darwin
import Foundation

extension EngineManager {
    /// Cheap snapshot for the desktop status item; does not query the image store.
    public func activityCounts() -> (runningContainers: Int, activeBuilds: Int) {
        (containers.values.count { !$0.isSystem && $0.state == "running" }, activeBuildCount)
    }

    public func beginBuildKitSolve() {
        activeBuildCount += 1
    }

    public func endBuildKitSolve() {
        activeBuildCount -= 1
    }

    /// Docker `GET /info` — host and daemon facts.
    public func systemInfo() async -> EngineSystemInfo {
        let containers = self.containers.values.filter { !$0.isSystem }
        let images = (try? await imageStore.list()) ?? []
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return EngineSystemInfo(
            id: daemonID,
            containers: containers.count,
            containersRunning: containers.filter { $0.state == "running" }.count,
            containersPaused: containers.filter { $0.state == "paused" }.count,
            containersStopped: containers.filter { $0.state == "exited" || $0.state == "created" }.count,
            images: images.count,
            dockerRootDir: imageStore.path.path,
            ncpu: ProcessInfo.processInfo.processorCount,
            memTotal: Self.hostMemoryBytes(),
            hostname: ProcessInfo.processInfo.hostName,
            operatingSystem: "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            kernelVersion: Self.kernelRelease(),
            architecture: Self.isAppleSilicon ? "aarch64" : "x86_64",
            eventListeners: await eventBus.listenerCount
        )
    }

    /// `GET /macker/storage` — real image-store path and that volume's capacity.
    public func storageInfo(includeUsage: Bool = false) async -> EngineStorageInfo {
        let path = imageStore.path
        let capacity = Self.volumeCapacity(forStorePath: path)
        let usage = includeUsage ? await Task.detached(priority: .utility) {
            Self.storeAllocatedUsage(path)
        }.value : nil
        return EngineStorageInfo(
            storePath: path.path,
            totalCapacity: capacity?.total,
            availableCapacity: capacity?.available,
            freeCapacity: capacity?.free,
            storeAllocatedBytes: usage?.total,
            imageCacheAllocatedBytes: usage?.imageCache
        )
    }

    /// Sum allocated file blocks, not logical sizes. Sparse files do not consume their full length.
    /// APFS clones can share blocks which are not distinguishable by inode.
    static func storeAllocatedUsage(_ directory: URL) -> (total: Int64, imageCache: Int64)? {
        let root = directory.resolvingSymlinksInPath()
        var rootStat = stat()
        guard lstat(root.path, &rootStat) == 0, rootStat.st_mode & S_IFMT == S_IFDIR else { return nil }
        var directories: [(url: URL, inCache: Bool)] = [(root, false)]
        var total: Int64 = 0
        var imageCache: Int64 = 0
        var hardLinks = Set<ino_t>()
        var cachedHardLinks = Set<ino_t>()
        while let directory = directories.popLast() {
            let entries: [URL]
            do {
                entries = try FileManager.default.contentsOfDirectory(at: directory.url, includingPropertiesForKeys: nil)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileReadNoPermission {
                continue
            } catch {
                return nil
            }
            for file in entries {
                var info = stat()
                if lstat(file.path, &info) != 0 {
                    if errno == ENOENT || errno == EACCES || errno == EPERM { continue }
                    return nil
                }
                guard info.st_dev == rootStat.st_dev else { continue }
                let inCache = directory.inCache || (directory.url == root && ["content", "unpacked"].contains(file.lastPathComponent))
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    directories.append((file, inCache))
                case S_IFREG:
                    let bytes = info.st_blocks * 512
                    if info.st_nlink <= 1 || hardLinks.insert(info.st_ino).inserted {
                        total += bytes
                    }
                    if inCache, info.st_nlink <= 1 || cachedHardLinks.insert(info.st_ino).inserted {
                        imageCache += bytes
                    }
                default:
                    break
                }
            }
        }
        return (total, imageCache)
    }

    /// Capacity of the volume that holds `storePath`. Nil when unconfirmed — never guesses `/` or the boot volume.
    private static func volumeCapacity(forStorePath storePath: URL) -> (total: Int64, available: Int64, free: Int64?)? {
        let path = storePath.path
        guard !path.isEmpty, path.hasPrefix("/") else { return nil }
        var probe = storePath
        if !FileManager.default.fileExists(atPath: probe.path) {
            var found = false
            while probe.path != "/" {
                probe = probe.deletingLastPathComponent()
                if FileManager.default.fileExists(atPath: probe.path) {
                    found = true
                    break
                }
            }
            guard found else { return nil }
        }
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let values = try? probe.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity.map(Int64.init),
              total > 0
        else { return nil }
        let available: Int64?
        if let important = values.volumeAvailableCapacityForImportantUsage {
            available = important
        } else if let free = values.volumeAvailableCapacity {
            available = Int64(free)
        } else {
            available = nil
        }
        guard let available, available >= 0 else { return nil }
        return (total, available, values.volumeAvailableCapacity.map(Int64.init))
    }

    /// Docker `GET /system/df`.
    public func diskUsage() async throws -> EngineDiskUsage {
        let images = try await listImages(all: true)
        var seen = Set<String>()
        var layersSize: Int64 = 0
        for image in try await imageStore.list() {
            guard let digests = try? await image.referencedDigests() else { continue }
            for digest in digests where seen.insert(digest).inserted {
                guard let content = try? await image.getContent(digest: digest) else { continue }
                layersSize += Int64((try? content.size()) ?? 0)
            }
        }
        return EngineDiskUsage(
            layersSize: layersSize,
            images: images,
            containers: self.containers.values.filter { !$0.isSystem }.map(\.summary),
            volumes: listVolumes()
        )
    }

    /// `GET /events`. `since` / `until` replay the in-memory buffer; live follows unless `until` is past.
    public func events(since: Date? = nil, until: Date? = nil) async -> AsyncStream<EngineEvent> {
        let live = until.map { $0 > Date() } ?? true
        let replay = since != nil || until != nil

        let history: [EngineEvent]
        let upstream: AsyncStream<EngineEvent>?
        if !live {
            history = await eventBus.buffered(since: since, until: until)
            upstream = nil
        } else if replay {
            (history, upstream) = await eventBus.subscribe(since: since, until: until)
        } else {
            history = []
            upstream = await eventBus.subscribe()
        }

        return AsyncStream { continuation in
            let worker = Task {
                for event in history {
                    if Task.isCancelled { break }
                    continuation.yield(event)
                }
                if let upstream {
                    for await event in upstream {
                        if Task.isCancelled { break }
                        if let until, event.time > until { break }
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            }
            let sleeper: Task<Void, Never>?
            if live, let until {
                sleeper = Task {
                    let delay = until.timeIntervalSinceNow
                    if delay > 0 {
                        try? await Task.sleep(for: .seconds(delay))
                    }
                    guard !Task.isCancelled else { return }
                    worker.cancel()
                    continuation.finish()
                }
            } else {
                sleeper = nil
            }
            continuation.onTermination = { _ in
                worker.cancel()
                sleeper?.cancel()
            }
        }
    }

    private static func hostMemoryBytes() -> Int64 {
        var size: UInt64 = 0
        var length = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &size, &length, nil, 0)
        return Int64(size)
    }

    private static func kernelRelease() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.release) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
    }
}
