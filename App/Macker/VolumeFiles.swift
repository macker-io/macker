import Darwin
import Foundation

/// Resolve local volume data relative to open directory descriptors rather than following
/// guest-controlled paths or reopening the volume by name after validation.
nonisolated struct VolumeFiles: Sendable {
    struct Entry: Identifiable, Sendable {
        enum Kind: Sendable { case directory, file, link, other }

        let name: String
        let kind: Kind
        let size: Int64
        var id: String { name }
    }

    static let previewLimit = 256 * 1024
    private let storePath: String
    private let name: String

    init(storePath: String, name: String, mountPoint: String) throws {
        guard storePath.hasPrefix("/"), Self.validComponent(name) else { throw AccessError.invalidPath }
        let store = URL(fileURLWithPath: storePath, isDirectory: true).standardizedFileURL
        let expected = store.appending(path: "volumes").appending(path: name).appending(path: "_data")
        guard mountPoint.hasPrefix("/"), URL(fileURLWithPath: mountPoint).standardizedFileURL.path == expected.path else {
            throw AccessError.invalidPath
        }
        self.storePath = store.path
        self.name = name
    }

    func list(_ path: [String]) throws -> [Entry] {
        let fd = try openDirectory(path)
        guard let directory = fdopendir(fd) else {
            let error = Self.systemError
            close(fd)
            throw error
        }
        defer { closedir(directory) }

        var entries: [Entry] = []
        while true {
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw Self.systemError }
                break
            }
            let name = withUnsafeBytes(of: &item.pointee.d_name) { bytes in
                bytes.bindMemory(to: CChar.self).baseAddress.flatMap { String(validatingCString: $0) }
            }
            guard let name, Self.validComponent(name) else { continue }
            var attributes = stat()
            guard fstatat(fd, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind: Entry.Kind = switch attributes.st_mode & S_IFMT {
            case S_IFDIR: .directory
            case S_IFREG: .file
            case S_IFLNK: .link
            default: .other
            }
            entries.append(Entry(name: name, kind: kind, size: attributes.st_size))
        }
        return entries.sorted {
            if ($0.kind == .directory) != ($1.kind == .directory) { return $0.kind == .directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func preview(_ path: [String], file: String) throws -> String {
        let (handle, size) = try openFile(path, file: file)
        defer { try? handle.close() }
        guard size <= Self.previewLimit else { throw AccessError.tooLarge }
        let data = try handle.read(upToCount: Self.previewLimit + 1) ?? Data()
        guard data.count <= Self.previewLimit else { throw AccessError.tooLarge }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { throw AccessError.unsupportedFile }
        return text
    }

    func download(_ path: [String], file: String, to destination: URL) throws {
        try requireOutsideVolume(destination)
        let (input, _) = try openFile(path, file: file)
        defer { try? input.close() }
        let draft = destination.deletingLastPathComponent().appending(path: ".macker-\(UUID()).download")
        let fd = open(draft.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.systemError }
        defer { try? FileManager.default.removeItem(at: draft) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try output.close()
        if rename(draft.path, destination.path) != 0 { throw Self.systemError }
    }

    private func openFile(_ path: [String], file: String) throws -> (FileHandle, Int64) {
        guard Self.validComponent(file) else { throw AccessError.invalidPath }
        let directory = try openDirectory(path)
        defer { close(directory) }
        var attributes = stat()
        guard fstatat(directory, file, &attributes, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.systemError }
        guard attributes.st_mode & S_IFMT == S_IFREG else { throw AccessError.unsupportedFile }
        let fd = openat(directory, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.systemError }
        if fstat(fd, &attributes) != 0 {
            let error = Self.systemError
            close(fd)
            throw error
        }
        guard attributes.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw AccessError.unsupportedFile
        }
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), attributes.st_size)
    }

    private func requireOutsideVolume(_ destination: URL) throws {
        let root = URL(fileURLWithPath: storePath).appending(path: "volumes/\(name)/_data")
            .resolvingSymlinksInPath().standardizedFileURL.path
        let output = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            .appending(path: destination.lastPathComponent).standardizedFileURL.path
        guard output != root, !output.hasPrefix(root + "/") else { throw AccessError.destinationInsideVolume }
    }

    func export(to destination: URL) throws {
        try requireOutsideVolume(destination)
        let draft = destination.deletingLastPathComponent().appending(path: ".macker-\(UUID()).tar.gz")
        defer { try? FileManager.default.removeItem(at: draft) }
        try archive(to: draft)
        if rename(draft.path, destination.path) != 0 { throw Self.systemError }
    }

    func archive(to url: URL) throws {
        let directory = try openDirectory([])
        defer { close(directory) }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.systemError }
        defer { close(fd) }
        // Default bsdtar traversal preserves symlinks as links; never use -L here.
        try Self.tar(["-czf", "-", "."], directory: directory, archive: fd, stream: STDOUT_FILENO)
    }

    func restoreClone(from archive: URL) throws {
        guard try list([]).isEmpty else { throw AccessError.cloneNotEmpty }
        let directory = try openDirectory([])
        defer { close(directory) }
        let fd = open(archive.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.systemError }
        defer { close(fd) }
        // Read only the archive created by this app. bsdtar checks symlink crossings and -k prevents overwrites.
        try Self.tar(["-xkpf", "-", "--no-same-owner"], directory: directory, archive: fd, stream: STDIN_FILENO)
    }

    private static func tar(_ arguments: [String], directory: Int32, archive: Int32, stream: Int32) throws {
        func check(_ result: Int32) throws {
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_addfchdir(&actions, directory))
        try check(posix_spawn_file_actions_adddup2(&actions, archive, stream))
        var argv = (["/usr/bin/tar"] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var environment = [strdup("LC_CTYPE=UTF-8"), nil]
        defer { environment.forEach { free($0) } }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, "/usr/bin/tar", &actions, nil, &argv, &environment))
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { throw systemError }
        }
        guard status == 0 else { throw AccessError.archiveFailed }
    }

    private func openDirectory(_ path: [String]) throws -> Int32 {
        guard path.allSatisfy(Self.validComponent) else { throw AccessError.invalidPath }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(storePath, flags)
        guard fd >= 0 else { throw Self.systemError }
        for component in ["volumes", name, "_data"] + path {
            let next = openat(fd, component, flags)
            let error = errno
            close(fd)
            guard next >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
            fd = next
        }
        return fd
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.utf8.contains(0)
    }

    private static var systemError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private enum AccessError: LocalizedError {
        case invalidPath, tooLarge, unsupportedFile, destinationInsideVolume, archiveFailed, cloneNotEmpty

        var errorDescription: String? {
            switch self {
            case .invalidPath: "This volume is not in the local Macker volume store."
            case .tooLarge: "This file is too large to preview."
            case .unsupportedFile: "Only regular UTF-8 text files can be previewed."
            case .destinationInsideVolume: "Choose a destination outside the source volume."
            case .archiveFailed: "The volume archive could not be copied. Check file permissions and available disk space."
            case .cloneNotEmpty: "The clone destination is not empty."
            }
        }
    }
}
