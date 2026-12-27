import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation

extension EngineManager {
    /// Pulls `name:tag` from a registry. SDK progress callbacks are bridged to an `AsyncSequence`.
    /// A missing `tag` on a name without an embedded tag/digest pulls every tag (Docker `pull -a`).
    public func pullImage(
        name: String,
        tag: String? = nil,
        platform: String? = nil,
        registryAuth: String? = nil
    ) -> AsyncThrowingStream<ImagePullEvent, Error> {
        let effectiveTag = tag.flatMap { $0.isEmpty ? nil : $0 }
        let reference: String
        let ociPlatform: Platform
        do {
            reference = try Self.normalizedReference(name: name, tag: effectiveTag)
            ociPlatform = try Self.containerPlatform(platform)
        } catch {
            return Self.failedImageProgress(error)
        }
        // Docker API: an empty tag with a name-only reference pulls all tags of the repository.
        if effectiveTag == nil,
            let parsed = try? Reference.parse(name),
            parsed.tag == nil, parsed.digest == nil
        {
            return pullAllTags(repository: Self.repository(from: reference), platform: ociPlatform, registryAuth: registryAuth)
        }
        let auth = authStore.authentication(reference: reference, header: registryAuth)
        let store = imageStore
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.status("Pulling from \(Self.repository(from: reference))", id: tag))

                    let progressState = ProgressAccumulator()
                    let image = try await store.pull(
                        reference: reference,
                        platform: ociPlatform,
                        auth: auth,
                        progress: { events in
                            let snapshot = await progressState.apply(events)
                            continuation.yield(
                                .progress(
                                    id: "download",
                                    status: "Downloading",
                                    current: snapshot.current,
                                    total: snapshot.total
                                )
                            )
                        }
                    )

                    continuation.yield(.status("Digest: \(image.digest)", id: nil))
                    continuation.yield(.status("Status: Downloaded newer image for \(reference)", id: nil))
                    await self.publish(
                        EngineEvent(
                            type: "image",
                            action: "pull",
                            actorID: image.digest,
                            attributes: ["name": reference]
                        )
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: RegistryErrorMapper.map(error, reference: reference, operation: .pull))
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// `docker pull -a`: list every tag of the repository and pull each one sequentially.
    private func pullAllTags(
        repository: String,
        platform: Platform,
        registryAuth: String?
    ) -> AsyncThrowingStream<ImagePullEvent, Error> {
        let auth = authStore.authentication(reference: repository, header: registryAuth)
        let store = imageStore
        let shortRepository = Self.repository(from: repository)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let tags = try await RegistryTags.list(reference: repository, auth: auth)
                    guard !tags.isEmpty else {
                        throw EngineError.pullFailed("no tags found for \(shortRepository)")
                    }

                    for tag in tags {
                        try Task.checkCancellation()
                        let tagReference = "\(repository):\(tag)"
                        continuation.yield(.status("Pulling from \(shortRepository)", id: tag))
                        let progressState = ProgressAccumulator()
                        let image = try await store.pull(
                            reference: tagReference,
                            platform: platform,
                            auth: auth,
                            progress: { events in
                                let snapshot = await progressState.apply(events)
                                continuation.yield(
                                    .progress(
                                        id: tag,
                                        status: "Downloading",
                                        current: snapshot.current,
                                        total: snapshot.total
                                    )
                                )
                            }
                        )
                        await self.publish(
                            EngineEvent(
                                type: "image",
                                action: "pull",
                                actorID: image.digest,
                                attributes: ["name": tagReference]
                            )
                        )
                        continuation.yield(.status("Digest: \(image.digest)", id: nil))
                        continuation.yield(.status("Status: Downloaded newer image for \(tagReference)", id: nil))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: RegistryErrorMapper.map(error, reference: repository, operation: .pull))
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Local OCI images grouped by digest, with size / created metadata.
    /// `all: false` hides dangling (untagged) images, matching `GET /images/json`.
    public func listImages(
        all: Bool = true, filters: [String: [String]] = [:], includeManifests: Bool = false
    ) async throws -> [EngineImageSummary] {
        let groups = try await imagesGroupedByDigest()
        let membersByDigest = Dictionary(uniqueKeysWithValues: groups.map { ($0.digest, $0.members) })
        var summaries: [EngineImageSummary] = []
        summaries.reserveCapacity(groups.count)
        for (digest, members) in groups {
            guard let primary = members.first else { continue }
            let tags = Self.uniqueDisplayTags(members.map(\.reference))
            let repoDigests = Self.repoDigests(members.map(\.reference), digest: digest)
            let manifests = await Self.imageManifests(of: primary, in: imageContentStore, includeUnavailable: includeManifests)
            let platforms = Self.availablePlatforms(in: manifests)
            let config: ContainerizationOCI.Image?
            if let platform = platforms.first {
                config = try? await primary.config(for: platform)
            } else {
                config = nil
            }
            summaries.append(
                EngineImageSummary(
                    id: digest,
                    repoTags: Array(Set(tags)).sorted(),
                    repoDigests: Array(Set(repoDigests)).sorted(),
                    created: config?.created.flatMap(ISO8601.parse) ?? Date(timeIntervalSince1970: 0),
                    size: await Self.totalSize(of: primary),
                    labels: config?.config?.labels ?? [:],
                    containers: containers.values.filter { $0.imageID == digest }.count,
                    platform: platforms.first?.description,
                    platforms: platforms.map(\.description),
                    manifests: includeManifests ? manifests : nil
                )
            )
        }
        var result = summaries.sorted { $0.id < $1.id }
        if let refs = filters["reference"], !refs.isEmpty {
            result = result.filter { summary in
                refs.contains { pattern in
                    FilterMatch.reference(pattern, references: summary.repoTags + summary.repoDigests)
                }
            }
        }
        if FilterMatch.isTrue(filters["dangling"]) {
            result = result.filter(\.isDangling)
        } else if FilterMatch.isFalse(filters["dangling"]) || !all {
            result = result.filter { !$0.isDangling }
        }
        if let labels = filters["label"], !labels.isEmpty {
            var kept: [EngineImageSummary] = []
            for summary in result {
                guard let primary = membersByDigest[summary.id]?.first else { continue }
                if FilterMatch.labels(await configLabels(of: primary), specs: labels) {
                    kept.append(summary)
                }
            }
            result = kept
        }
        if let before = filters["before"]?.first {
            let date = await Self.createdDate(of: try await resolveImage(before))
            result = result.filter { $0.created < date }
        }
        if let since = filters["since"]?.first {
            let date = await Self.createdDate(of: try await resolveImage(since))
            result = result.filter { $0.created > date }
        }
        return result
    }

    /// Image config labels for the preferred platform.
    func configLabels(of image: Containerization.Image) async -> [String: String] {
        let platform = await Self.preferredPlatform(for: image)
        return (try? await image.config(for: platform))?.config?.labels ?? [:]
    }

    public func inspectImage(name: String, platform raw: String? = nil) async throws -> EngineImageInspect {
        let image = try await resolveImage(name)
        let manifests = await Self.imageManifests(of: image, in: imageContentStore, includeUnavailable: false)
        let platforms = Self.availablePlatforms(in: manifests)
        let platform: Platform
        if let raw, !raw.isEmpty {
            let requested = try Self.buildPlatform(raw)
            guard let selected = platforms.first(where: { $0 == requested }) else {
                throw EngineError.imageNotFound("Image \(name) has no downloaded variant for \(requested.description)")
            }
            platform = selected
        } else if let preferred = platforms.first {
            platform = preferred
        } else {
            platform = await Self.preferredPlatform(for: image)
        }
        return try await inspectImage(image, platform: platform, platforms: platforms.map(\.description))
    }

    func inspectImage(
        _ image: Containerization.Image, platform: Platform, platforms: [String] = []
    ) async throws -> EngineImageInspect {
        let siblings = try await imageStore.list().filter { $0.digest == image.digest }
        let tags = Self.uniqueDisplayTags(siblings.map(\.reference))
        let repoDigests = Self.repoDigests(siblings.map(\.reference), digest: image.digest)
        let config = try? await image.config(for: platform)
        let created = config?.created ?? ISO8601.string(from: Date(timeIntervalSince1970: 0))

        return EngineImageInspect(
            id: image.digest,
            repoTags: Array(Set(tags)).sorted(),
            repoDigests: Array(Set(repoDigests)).sorted(),
            created: created,
            author: config?.author ?? "",
            architecture: config?.architecture ?? platform.architecture,
            os: config?.os ?? platform.os,
            platforms: platforms,
            size: await Self.totalSize(of: image),
            env: config?.config?.env ?? [],
            cmd: config?.config?.cmd ?? [],
            entrypoint: config?.config?.entrypoint ?? [],
            user: config?.config?.user ?? "",
            workingDir: config?.config?.workingDir ?? "",
            labels: config?.config?.labels ?? [:],
            layers: config?.rootfs.diffIDs ?? [],
            exposedPorts: await Self.exposedPorts(of: image, platform: platform),
            volumes: await Self.volumePaths(of: image, platform: platform),
            shell: await Self.shell(of: image, platform: platform),
            healthcheck: await Self.healthcheck(of: image, platform: platform)
        )
    }

    /// Deletes one image. Without `force` Docker semantics apply: an image used by a container
    /// is a conflict, and a multi-tag image only gets the requested reference untagged.
    /// `noPrune` keeps orphaned layer blobs and the unpacked runtime cache.
    public func deleteImage(name: String, force: Bool = false, noPrune: Bool = false) async throws -> [EngineImageDeleteItem] {
        let lookup = try await resolveImageLookup(name)
        let image = lookup.image
        let digest = image.digest
        let reference = image.reference
        let siblings = (try? await imageStore.list().filter { $0.digest == digest }) ?? [image]
        let inUse = imageInUse(digest: digest, members: siblings)

        if !force {
            if inUse {
                throw EngineError.conflict(
                    "conflict: unable to remove repository reference \"\(reference)\" (must force) - image is being used by a container"
                )
            }
            let named = siblings.filter { !Self.isDigestReference($0.reference) }
            // Short ID / digest lookup must keep Docker's multi-tag protection; exact tag names do not.
            let byID = lookup.byID
            if byID, named.count > 1 {
                throw EngineError.conflict(
                    "conflict: unable to delete \(digest) (must force) - image is referenced in multiple repositories"
                )
            }
            if !byID, named.contains(where: { $0.reference != reference }) {
                try await imageStore.delete(reference: reference, performCleanup: false)
                await publishImage(action: "untag", digest: digest, name: reference)
                return [EngineImageDeleteItem(untagged: reference, deleted: nil)]
            }

            // A digest reference retains content for containers, but is not a second tag.
            for sibling in siblings {
                try await imageStore.delete(reference: sibling.reference, performCleanup: false)
            }
            if !noPrune {
                _ = try await imageStore.cleanUpOrphanedBlobs()
                dropUnpackedCache(digest: digest)
            }
            var items: [EngineImageDeleteItem] = []
            for tag in named.map(\.reference) {
                items.append(EngineImageDeleteItem(untagged: tag, deleted: nil))
                await publishImage(action: "untag", digest: digest, name: tag)
            }
            await publishImage(action: "delete", digest: digest, name: reference)
            items.append(EngineImageDeleteItem(untagged: nil, deleted: digest))
            return items
        }

        // Preserve the digest reference and its blobs while any container uses the image.
        if inUse { try await retainImage(image) }
        var items: [EngineImageDeleteItem] = []
        for sibling in siblings where !inUse || sibling.reference != digest {
            try? await imageStore.delete(reference: sibling.reference, performCleanup: false)
            items.append(EngineImageDeleteItem(untagged: sibling.reference, deleted: nil))
            await publishImage(action: "untag", digest: digest, name: sibling.reference)
        }
        if !inUse {
            if !noPrune {
                _ = try? await imageStore.cleanUpOrphanedBlobs()
                dropUnpackedCache(digest: digest)
            }
            items.append(EngineImageDeleteItem(untagged: nil, deleted: digest))
            await publishImage(action: "delete", digest: digest, name: reference)
        }
        return items
    }

    /// Pull and create accept the same image platforms; only boot requires installed Linux Rosetta.
    static func containerPlatform(_ raw: String?) throws -> Platform {
        let requested = try buildPlatform(raw)
        let native = Platform.current
        if requested == native { return requested }
        if native.architecture == "arm64", requested == Platform(arch: "amd64", os: "linux") { return requested }
        throw EngineError.invalidArgument("platform \(requested.description) is not supported")
    }

    func platformForContainer(image: Containerization.Image, requested raw: String?) async throws -> Platform {
        let requested = try Self.containerPlatform(raw)
        // A pulled OCI index can list variants whose manifests weren't downloaded.
        if (try? await image.config(for: requested)) != nil { return requested }
        if raw?.isEmpty != false {
            let amd64 = Platform(arch: "amd64", os: "linux")
            if Platform.current.architecture == "arm64", (try? await image.config(for: amd64)) != nil {
                return amd64
            }
        }
        throw EngineError.imageNotFound("No such image: \(image.reference) for platform \(requested.description)")
    }

    func retainImage(_ image: Containerization.Image) async throws {
        if image.reference == image.digest { return }
        _ = try await imageStore.create(description: .init(reference: image.digest, descriptor: image.descriptor))
    }

    func resolveContainerImage(_ container: EngineContainer) async throws -> Containerization.Image {
        guard !container.imageID.isEmpty else { return try await resolveImage(container.image) }
        let image = try await resolveImage(container.imageID)
        guard image.digest == container.imageID else {
            throw EngineError.imageNotFound("No such image: \(container.imageID)")
        }
        return image
    }

    /// Backfill digest references for stores created before images were retained at create time.
    public func retainRestoredContainerImages() async throws {
        let ids = Set(containers.values.map(\.imageID).filter { !$0.isEmpty })
        let images = try await imageStore.list()
        let retained = Set(images.filter { $0.reference == $0.digest }.map(\.digest))
        for id in ids.subtracting(retained) {
            if let image = images.first(where: { $0.digest == id }) { try await retainImage(image) }
        }
    }

    func resolveImage(_ name: String) async throws -> Containerization.Image {
        try await resolveImageLookup(name).image
    }

    /// Exact names and tags win. Bare hex / `sha256:` prefixes then select a unique digest.
    func resolveImageLookup(_ name: String) async throws -> (image: Containerization.Image, byID: Bool) {
        let decoded = name.removingPercentEncoding ?? name
        for candidate in Self.lookupCandidates(decoded) {
            do {
                let image = try await imageStore.get(reference: candidate)
                // Classify by the actual match, not input syntax: a `sha256:<64-hex>` repository
                // tag can resolve an image whose digest differs, and must stay a name lookup.
                let byID = image.digest == decoded || image.digest == candidate
                return (image, byID)
            } catch let error as ContainerizationError where error.code == .notFound {
                continue
            }
        }

        let images = try await imageStore.list()
        if let match = images.first(where: { Self.matchesName($0, name: decoded) }) {
            return (match, match.digest == decoded)
        }
        if let prefix = Self.digestIDPrefix(decoded) {
            let digest = try Self.resolveDigestPrefix(prefix, in: images.map(\.digest))
            if let digest, let image = images.first(where: { $0.digest == digest }) {
                return (image, true)
            }
        }
        throw EngineError.imageNotFound("No such image: \(decoded)")
    }

    static func normalizedReference(name: String, tag: String?) throws -> String {
        do {
            var parsed = try Reference.parse(name)
            if parsed.domain == nil {
                parsed = try Reference(path: parsed.path, domain: "docker.io", tag: parsed.tag, digest: parsed.digest)
            }
            if let tag, !tag.isEmpty, parsed.tag == nil, parsed.digest == nil {
                parsed = try parsed.withTag(tag)
            }
            parsed.normalize()
            return parsed.description
        } catch {
            throw EngineError.invalidReference("invalid image reference \(name): \(error.localizedDescription)")
        }
    }

    static func lookupCandidates(_ name: String) -> [String] {
        var candidates = [name]
        if !name.contains(":"), !name.contains("@"), !name.hasPrefix("sha256:") {
            candidates.append("\(name):latest")
        }
        if let normalized = try? normalizedReference(name: name, tag: name.contains(":") ? nil : "latest") {
            candidates.append(normalized)
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    static func matches(_ image: Containerization.Image, name: String) -> Bool {
        if matchesName(image, name: name) { return true }
        guard let prefix = digestIDPrefix(name) else { return false }
        return digestHex(image.digest).hasPrefix(prefix)
    }

    /// Tag / alias equality only. Digest ID prefixes are resolved separately so ambiguity can fail.
    static func matchesName(_ image: Containerization.Image, name: String) -> Bool {
        if image.reference == name { return true }
        if image.digest == name { return true }
        if aliases(for: image.reference).contains(name) { return true }
        if !name.contains(":"), aliases(for: image.reference).contains("\(name):latest") { return true }
        return false
    }

    /// CLI short IDs and partial digests. Rejects non-hex names so repository paths stay names.
    static func digestIDPrefix(_ name: String) -> String? {
        let hex: Substring
        if name.hasPrefix("sha256:") {
            hex = name.dropFirst("sha256:".count)
        } else if !name.isEmpty, !name.contains(":"), !name.contains("/"), !name.contains("@") {
            hex = name[...]
        } else {
            return nil
        }
        guard (1...64).contains(hex.count), hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return hex.lowercased()
    }

    static func digestHex(_ digest: String) -> String {
        digest.hasPrefix("sha256:") ? String(digest.dropFirst("sha256:".count)) : digest
    }

    /// Unique digest for a hex prefix. Same digest under many tags is not ambiguous; distinct digests are.
    static func resolveDigestPrefix(_ prefix: String, in digests: [String]) throws -> String? {
        let matches = Set(digests.filter { digestHex($0).hasPrefix(prefix) })
        switch matches.count {
        case 0: return nil
        case 1: return matches.first
        default: throw EngineError.conflict("image \(prefix) is ambiguous (\(matches.count) matches)")
        }
    }

    /// Names that resolve to this reference. Short Hub names stay valid for `run`/`rmi`;
    /// they are not extra `RepoTags` in `images` / inspect.
    static func aliases(for reference: String) -> [String] {
        var tags = [reference]
        if reference.hasPrefix("docker.io/library/") {
            tags.append(String(reference.dropFirst("docker.io/library/".count)))
        }
        if reference.hasPrefix("registry-1.docker.io/library/") {
            tags.append(String(reference.dropFirst("registry-1.docker.io/library/".count)))
        }
        if reference.hasPrefix("docker.io/") {
            tags.append(String(reference.dropFirst("docker.io/".count)))
        }
        return tags
    }

    /// One row per stored tag. Prefer the fully-qualified name when a Hub short alias is also stored.
    static func uniqueDisplayTags(_ references: [String]) -> [String] {
        let stored = Array(Set(references))
        return stored.filter { tag in
            if isDigestReference(tag) { return false }
            return !stored.contains { other in
                other != tag && aliases(for: other).contains(tag)
            }
        }.sorted()
    }

    /// `name@digest` per repository. A bare-digest reference (an untagged build result) has no
    /// repository, so it contributes nothing, like Docker's empty `RepoDigests` for it.
    static func repoDigests(_ references: [String], digest: String) -> [String] {
        references.filter { !isDigestReference($0) }.map { "\(repository(from: $0))@\(digest)" }
    }

    static func isDigestReference(_ reference: String) -> Bool {
        guard reference.hasPrefix("sha256:"), !reference.contains("/") else { return false }
        let hex = reference.dropFirst("sha256:".count)
        return hex.count == 64 && hex.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func repository(from reference: String) -> String {
        if let at = reference.firstIndex(of: "@") {
            return String(reference[..<at])
        }
        if let colon = reference.lastIndex(of: ":"), !reference[colon...].contains("/") {
            return String(reference[..<colon])
        }
        return reference
    }

    /// Hub short names (`alpine`) and `docker.io/library/alpine` are the same repository.
    static func canonicalRepository(_ reference: String) -> String {
        let repo = repository(from: reference)
        if let normalized = try? normalizedReference(name: repo, tag: nil) {
            return repository(from: normalized)
        }
        return repo
    }

    static func sameRepository(_ lhs: String, _ rhs: String) -> Bool {
        canonicalRepository(lhs) == canonicalRepository(rhs)
    }

    /// Only inspect the local index and blobs: tree listing never fetches missing manifests.
    static func imageManifests(
        of image: Containerization.Image, in store: LocalContentStore, includeUnavailable: Bool
    ) async -> [EngineImageManifest] {
        guard let index = try? await image.index() else { return [] }
        var results: [EngineImageManifest] = []
        for descriptor in index.manifests {
            guard Self.isManifest(descriptor.mediaType), !Self.isBuildKitAttestation(descriptor),
                  let platform = descriptor.platform, !platform.os.isEmpty, platform.os != "unknown",
                  !platform.architecture.isEmpty, platform.architecture != "unknown" else { continue }
            let manifest: Manifest? = try? await store.get(digest: descriptor.digest)
            let config: ContainerizationOCI.Image?
            if let manifest {
                config = try? await store.get(digest: manifest.config.digest)
            } else {
                config = nil
            }
            let matches = config?.os == platform.os && config?.architecture == platform.architecture
            if !includeUnavailable && !matches { continue }

            var blobs = [descriptor]
            if let manifest {
                blobs += [manifest.config] + manifest.layers
            }
            var checked: Set<String> = []
            var complete = true
            var total: Int64 = 0
            for blob in blobs where checked.insert(blob.digest).inserted {
                guard let expected = UInt64(exactly: blob.size),
                      let file = try? await store.get(digest: blob.digest),
                      (try? file.size()) == expected else {
                    complete = false
                    continue
                }
                let (sum, overflow) = total.addingReportingOverflow(blob.size)
                total = overflow ? Int64.max : sum
            }
            let available = complete && matches
            if available || includeUnavailable {
                results.append(.init(descriptor: descriptor, platform: platform, available: available, contentSize: total))
            }
        }
        return results
    }

    private static func availablePlatforms(in manifests: [EngineImageManifest]) -> [Platform] {
        Set(manifests.filter(\.available).map(\.platform)).sorted {
            if ($0 == .current) != ($1 == .current) { return $0 == .current }
            return $0.description < $1.description
        }
    }

    static func preferredPlatform(for image: Containerization.Image) async -> Platform {
        if let _ = try? await image.config(for: .current) {
            return .current
        }
        if let index = try? await image.index(),
            let platform = index.manifests.compactMap(\.platform).first
        {
            return platform
        }
        return .current
    }

    static func createdDate(of image: Containerization.Image) async -> Date {
        let platform = await preferredPlatform(for: image)
        guard let created = try? await image.config(for: platform).created else {
            return Date(timeIntervalSince1970: 0)
        }
        return ISO8601.parse(created) ?? Date(timeIntervalSince1970: 0)
    }

    static func totalSize(of image: Containerization.Image) async -> Int64 {
        guard let digests = try? await image.referencedDigests() else { return 0 }
        var total: Int64 = 0
        for digest in Set(digests) {
            guard let content = try? await image.getContent(digest: digest) else { continue }
            total += Int64((try? content.size()) ?? 0)
        }
        return total
    }

    /// Docker stores `ExposedPorts` on the image config; OCI ImageConfig drops that field.
    static func exposedPorts(of image: Containerization.Image, platform: Platform) async -> [EnginePortBinding] {
        guard let manifest = try? await image.manifest(for: platform),
            let content = try? await image.getContent(digest: manifest.config.digest),
            let blob: ImageExposedPortsBlob = try? content.decode()
        else {
            return []
        }
        var ports: [EnginePortBinding] = []
        for key in blob.config?.ExposedPorts?.keys.sorted() ?? [] {
            if let parsed = try? EnginePortBinding.parseExposed(key) {
                ports.append(parsed)
            }
        }
        return ports
    }

    static func volumePaths(of image: Containerization.Image, platform: Platform) async -> [String] {
        guard let blob = await Self.dockerConfigBlob(of: image, platform: platform) else { return [] }
        return blob.config?.Volumes?.keys.sorted() ?? []
    }

    static func shell(of image: Containerization.Image, platform: Platform) async -> [String] {
        guard let blob = await Self.dockerConfigBlob(of: image, platform: platform) else { return [] }
        return blob.config?.Shell ?? []
    }

    private static func dockerConfigBlob(of image: Containerization.Image, platform: Platform) async -> ImageExposedPortsBlob? {
        guard let manifest = try? await image.manifest(for: platform),
            let content = try? await image.getContent(digest: manifest.config.digest),
            let blob: ImageExposedPortsBlob = try? content.decode()
        else {
            return nil
        }
        return blob
    }

    /// Docker stores `Healthcheck` on the image config; OCI ImageConfig drops that field.
    static func healthcheck(of image: Containerization.Image, platform: Platform) async -> EngineHealthcheck? {
        guard let manifest = try? await image.manifest(for: platform),
            let content = try? await image.getContent(digest: manifest.config.digest),
            let blob: ImageExposedPortsBlob = try? content.decode(),
            let raw = blob.config?.Healthcheck
        else {
            return nil
        }
        let parsed = EngineHealthcheck(
            test: raw.Test ?? [],
            intervalNanos: raw.Interval ?? 0,
            timeoutNanos: raw.Timeout ?? 0,
            startPeriodNanos: raw.StartPeriod ?? 0,
            startIntervalNanos: raw.StartInterval ?? 0,
            retries: raw.Retries ?? 0
        )
        return parsed.isDisabled ? nil : parsed
    }

    public func imageHistory(name: String, platform rawPlatform: String? = nil) async throws -> [EngineImageHistoryItem] {
        let image = try await resolveImage(name)
        let platform: Platform
        if let rawPlatform, !rawPlatform.isEmpty {
            platform = try Self.buildPlatform(rawPlatform)
        } else {
            platform = await Self.preferredPlatform(for: image)
        }
        let manifest = try await image.manifest(for: platform)
        let configBlob = try await image.getContent(digest: manifest.config.digest)
        let config: ContainerizationOCI.Image = try configBlob.decode()
        var layerSizes: [Int64] = []
        layerSizes.reserveCapacity(manifest.layers.count)
        for layer in manifest.layers {
            let content: Content? = ImageLayerSize.isGzip(layer.mediaType) ? try? await image.getContent(digest: layer.digest) : nil
            layerSizes.append(ImageLayerSize.uncompressed(layer, content: content))
        }
        return EngineImageHistoryItem.from(
            history: config.history ?? [],
            layerSizes: layerSizes,
            imageDigest: image.digest,
            tags: [image.reference]
        )
    }

    public func tagImage(name: String, repo: String, tag: String?) async throws {
        let image = try await resolveImage(name)
        let newReference = try Self.normalizedReference(name: repo, tag: tag ?? "latest")
        _ = try await imageStore.tag(existing: image.reference, new: newReference)
        await publish(
            EngineEvent(
                type: "image",
                action: "tag",
                actorID: image.digest,
                attributes: ["name": newReference]
            )
        )
    }

    /// Pushes `name:tag` to a registry. An empty `tag` on a name-only reference pushes
    /// every local tag of the repository (Docker `push -a` / empty API `tag`).
    public func pushImage(
        name: String,
        tag: String?,
        platform: String? = nil,
        registryAuth: String? = nil
    ) -> AsyncThrowingStream<ImagePullEvent, Error> {
        let effectiveTag = tag.flatMap { $0.isEmpty ? nil : $0 }
        if effectiveTag == nil,
            let parsed = try? Reference.parse(name.removingPercentEncoding ?? name),
            parsed.tag == nil, parsed.digest == nil
        {
            return pushAllTags(name: name.removingPercentEncoding ?? name, platform: platform, registryAuth: registryAuth)
        }
        return pushSingleImage(name: name, tag: effectiveTag, platform: platform, registryAuth: registryAuth)
    }

    private func pushSingleImage(
        name: String,
        tag: String?,
        platform: String?,
        registryAuth: String?
    ) -> AsyncThrowingStream<ImagePullEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var reference = name
                do {
                    let ociPlatform = try Self.buildPlatform(platform)
                    let image = try await self.resolveImage(name)
                    reference = image.reference
                    if let tag {
                        reference = try Self.normalizedReference(name: Self.repository(from: reference), tag: tag)
                    }
                    let auth = self.authStore.authentication(reference: reference, header: registryAuth)
                    continuation.yield(.status("The push refers to repository [\(Self.repository(from: reference))]", id: nil))

                    let progressState = ProgressAccumulator()
                    try await self.imageStore.push(
                        reference: reference,
                        platform: ociPlatform,
                        auth: auth,
                        progress: { events in
                            let snapshot = await progressState.apply(events)
                            continuation.yield(
                                .progress(
                                    id: "upload",
                                    status: "Pushing",
                                    current: snapshot.current,
                                    total: snapshot.total
                                )
                            )
                        }
                    )
                    continuation.yield(.status("Digest: \(image.digest)", id: nil))
                    await self.publish(
                        EngineEvent(
                            type: "image",
                            action: "push",
                            actorID: image.digest,
                            attributes: ["name": reference]
                        )
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: RegistryErrorMapper.map(error, reference: reference, operation: .push))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `docker push -a`: push every local tag of the repository sequentially.
    private func pushAllTags(
        name: String,
        platform: String?,
        registryAuth: String?
    ) -> AsyncThrowingStream<ImagePullEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let ociPlatform = try Self.buildPlatform(platform)
                    let normalized = try Self.normalizedReference(name: name, tag: nil)
                    let repository = Self.repository(from: normalized)
                    let references = try await self.imageStore.list()
                        .map(\.reference)
                        .filter { Self.canonicalRepository($0) == repository }
                        .sorted()
                    guard !references.isEmpty else {
                        throw EngineError.imageNotFound("An image does not exist locally with the tag: \(name)")
                    }
                    continuation.yield(.status("The push refers to repository [\(repository)]", id: nil))
                    for reference in references {
                        try Task.checkCancellation()
                        let tag = Self.tag(from: reference) ?? "latest"
                        let auth = self.authStore.authentication(reference: reference, header: registryAuth)
                        let progressState = ProgressAccumulator()
                        try await self.imageStore.push(
                            reference: reference,
                            platform: ociPlatform,
                            auth: auth,
                            progress: { events in
                                let snapshot = await progressState.apply(events)
                                continuation.yield(
                                    .progress(
                                        id: tag,
                                        status: "Pushing",
                                        current: snapshot.current,
                                        total: snapshot.total
                                    )
                                )
                            }
                        )
                        let image = try await self.imageStore.get(reference: reference)
                        continuation.yield(.status("Digest: \(image.digest)", id: tag))
                        await self.publish(
                            EngineEvent(
                                type: "image",
                                action: "push",
                                actorID: image.digest,
                                attributes: ["name": reference]
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: RegistryErrorMapper.map(error, reference: name, operation: .push))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func tag(from reference: String) -> String? {
        guard !reference.contains("@"),
            let colon = reference.lastIndex(of: ":"), !reference[colon...].contains("/")
        else { return nil }
        return String(reference[reference.index(after: colon)...])
    }

    private static func failedImageProgress(_ error: Error) -> AsyncThrowingStream<ImagePullEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    public func pruneImages(danglingOnly: Bool, until: Date?, labels: [String] = [], excludedLabels: [String] = []) async throws -> EngineImagePruneResult {
        var deleted: [EngineImageDeleteItem] = []
        var reclaimed: Int64 = 0

        for (digest, members) in try await imagesGroupedByDigest() {
            guard let primary = members.first else { continue }
            if danglingOnly, !Self.uniqueDisplayTags(members.map(\.reference)).isEmpty { continue }
            if imageInUse(digest: digest, members: members) { continue }
            if let until {
                let created = await Self.createdDate(of: primary)
                if created >= until { continue }
            }
            if !labels.isEmpty || !excludedLabels.isEmpty {
                let platform = await Self.preferredPlatform(for: primary)
                let actual = try await primary.config(for: platform).config?.labels ?? [:]
                guard FilterMatch.labels(actual, specs: labels),
                      !excludedLabels.contains(where: { FilterMatch.labels(actual, specs: [$0]) })
                else { continue }
            }

            let size = await Self.totalSize(of: primary)
            var leftover = false
            for image in members {
                do {
                    try await imageStore.delete(reference: image.reference, performCleanup: false)
                    deleted.append(EngineImageDeleteItem(untagged: image.reference, deleted: nil))
                    await publishImage(action: "untag", digest: digest, name: image.reference)
                } catch {
                    leftover = true
                }
            }
            if !leftover {
                deleted.append(EngineImageDeleteItem(untagged: nil, deleted: digest))
                reclaimed += size
                dropUnpackedCache(digest: digest)
                await publishImage(action: "delete", digest: digest, name: digest)
            }
        }

        _ = try await imageStore.cleanUpOrphanedBlobs()
        return EngineImagePruneResult(deleted: deleted, spaceReclaimed: reclaimed)
    }

    private func imageInUse(digest: String, members: [Containerization.Image]) -> Bool {
        containers.values.contains { container in
            if !container.imageID.isEmpty { return container.imageID == digest }
            guard !container.image.isEmpty else { return false }
            return members.contains { Self.matches($0, name: container.image) }
        }
    }

    private func imagesGroupedByDigest() async throws -> [(digest: String, members: [Containerization.Image])] {
        var groups: [String: [Containerization.Image]] = [:]
        for image in try await imageStore.list() {
            groups[image.digest, default: []].append(image)
        }
        return groups.sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) }
    }

    public func searchImages(
        term: String,
        limit: Int,
        filters: [String: [String]] = [:]
    ) async throws -> [EngineImageSearchResult] {
        let requested = max(1, min(limit, 100))
        // Filters are client-side; fetch a full Hub page so `--limit` still applies after matching.
        let pageSize = filters.isEmpty ? requested : 100
        var components = URLComponents(string: "https://hub.docker.com/v2/search/repositories/")!
        components.queryItems = [
            URLQueryItem(name: "query", value: term),
            URLQueryItem(name: "page_size", value: String(pageSize)),
        ]
        guard let url = components.url else {
            throw EngineError.invalidReference("invalid search term")
        }

        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw EngineError.pullFailed("Docker Hub search failed")
        }

        let decoded = try JSONDecoder().decode(HubSearchResponse.self, from: data)
        let items = (decoded.results ?? []).map {
            EngineImageSearchResult(
                name: $0.repoName ?? $0.name ?? "",
                description: $0.shortDescription ?? $0.description ?? "",
                starCount: $0.starCount ?? 0,
                isOfficial: $0.isOfficial ?? false,
                isAutomated: $0.isAutomated ?? false
            )
        }
        return Array(try Self.filterSearchResults(items, filters: filters).prefix(requested))
    }

    static func filterSearchResults(
        _ items: [EngineImageSearchResult],
        filters: [String: [String]]
    ) throws -> [EngineImageSearchResult] {
        var result = items
        for (key, values) in filters {
            switch key {
            case "stars":
                let minima = try values.map { value -> Int in
                    guard let count = Int(value) else {
                        throw EngineError.invalidArgument("invalid filter \"stars=\(value)\"")
                    }
                    return count
                }
                let minimum = minima.max() ?? 0
                result = result.filter { $0.starCount >= minimum }
            case "is-official":
                guard let want = searchBool(values) else {
                    throw EngineError.invalidArgument("invalid filter \"is-official\"")
                }
                result = result.filter { $0.isOfficial == want }
            case "is-automated":
                guard let want = searchBool(values) else {
                    throw EngineError.invalidArgument("invalid filter \"is-automated\"")
                }
                result = result.filter { $0.isAutomated == want }
            default:
                throw EngineError.invalidArgument("invalid filter \"\(key)\"")
            }
        }
        return result
    }

    private static func searchBool(_ values: [String]) -> Bool? {
        if FilterMatch.isTrue(values) { return true }
        if FilterMatch.isFalse(values) { return false }
        return nil
    }

    /// Exports images as an OCI-layout tar. Defaults to the host platform (pulls are
    /// platform-filtered); `--platform` picks a different single manifest.
    public func exportImages(names: [String], platform: String? = nil) async throws -> Data {
        guard !names.isEmpty else {
            throw EngineError.invalidReference("at least one image name is required")
        }
        var references: [String] = []
        for name in names {
            references.append(try await resolveImage(name).reference)
        }
        let work = try Self.makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: work) }

        let oci = work.appendingPathComponent("oci", isDirectory: true)
        try FileManager.default.createDirectory(at: oci, withIntermediateDirectories: true)
        try await imageStore.save(references: references, out: oci, platform: Self.buildPlatform(platform))

        let tar = work.appendingPathComponent("images.tar")
        try Self.runTar(["-C", oci.path, "-cf", tar.path, "."])
        return try Data(contentsOf: tar)
    }

    public func loadImages(from tar: Data) async throws -> [String] {
        guard !tar.isEmpty else {
            throw EngineError.loadFailed("empty image archive")
        }
        let work = try Self.makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: work) }
        let tarFile = work.appendingPathComponent("images.tar")
        try tar.write(to: tarFile)
        return try await loadImages(fromArchive: tarFile)
    }

    public func loadImages(fromArchive tar: URL) async throws -> [String] {
        guard (try? TarArchive.size(of: tar)) ?? 0 > 0 else {
            throw EngineError.loadFailed("empty image archive")
        }
        let work = try Self.makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: work) }

        let dest = work.appendingPathComponent("oci", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try Self.runTar(["-C", dest.path, "-xf", tar.path])

        let root = Self.findOCILayout(in: dest) ?? dest
        let images = try await imageStore.load(from: root)
        for image in images {
            await publish(
                EngineEvent(
                    type: "image",
                    action: "load",
                    actorID: image.digest,
                    attributes: ["name": image.reference]
                )
            )
        }
        return images.map(\.reference)
    }

    private static func makeWorkDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("macker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func runTar(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "tar failed"
            throw EngineError.exportFailed(message)
        }
    }

    private static func findOCILayout(in directory: URL) -> URL? {
        let layout = directory.appendingPathComponent("oci-layout")
        if FileManager.default.fileExists(atPath: layout.path) {
            return directory
        }
        let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for child in children where child.hasDirectoryPath {
            if FileManager.default.fileExists(atPath: child.appendingPathComponent("oci-layout").path) {
                return child
            }
        }
        return nil
    }
}

private struct HubSearchResponse: Decodable {
    let results: [HubSearchResult]?

    struct HubSearchResult: Decodable {
        let repoName: String?
        let name: String?
        let shortDescription: String?
        let description: String?
        let starCount: Int?
        let isOfficial: Bool?
        let isAutomated: Bool?

        enum CodingKeys: String, CodingKey {
            case repoName = "repo_name"
            case name
            case shortDescription = "short_description"
            case description
            case starCount = "star_count"
            case isOfficial = "is_official"
            case isAutomated = "is_automated"
        }
    }
}

private struct ImageExposedPortsBlob: Decodable {
    var config: Config?

    struct Config: Decodable {
        var ExposedPorts: [String: Empty]?
        var Volumes: [String: Empty]?
        var Shell: [String]?
        var Healthcheck: Healthcheck?

        struct Empty: Decodable {}
        struct Healthcheck: Decodable {
            var Test: [String]?
            var Interval: Int64?
            var Timeout: Int64?
            var StartPeriod: Int64?
            var StartInterval: Int64?
            var Retries: Int?
        }
    }
}

/// Serializes SDK `ProgressEvent` batches into running totals for Docker-style progress.
actor ProgressAccumulator {
    private var current: Int64 = 0
    private var total: Int64 = 0

    func apply(_ events: [ProgressEvent]) -> (current: Int64, total: Int64) {
        for event in events {
            switch event {
            case .addSize(let value):
                current += value
            case .addTotalSize(let value):
                total += value
            case .addItems, .addTotalItems:
                break
            }
        }
        return (current, total)
    }
}
