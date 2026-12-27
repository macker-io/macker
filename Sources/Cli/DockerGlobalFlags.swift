import ContainerEngine
import Foundation

/// Docker global flags that apply before the subcommand (`-H`, `--context`, `--config`).
public enum DockerGlobalFlags {
    static func reset() {
        host = nil
        context = nil
        configDirectory = nil
    }

    /// `--host` / `-H` from this invocation. Wins over the environment and the current context.
    nonisolated(unsafe) static var host: String?
    /// `--context` / `-c` from this invocation.
    nonisolated(unsafe) static var context: String?
    /// `--config` directory, otherwise `DOCKER_CONFIG`.
    nonisolated(unsafe) static var configDirectory: URL?

    /// Strips leading global flags and records them. Later flags are left for ArgumentParser.
    public static func install(from arguments: [String]) -> [String] {
        guard let program = arguments.first else { return arguments }
        var kept = [program]
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "compose" || arg == "kubectl" || arguments[index...].starts(with: ["k3s", "kubectl"]) {
                kept.append(contentsOf: arguments[index...])
                break
            }
            if arg == "--" || !arg.hasPrefix("-") || arg == "-" {
                kept.append(contentsOf: rewriteNetworkBooleans(rewriteHelpShortFlag(Array(arguments[index...]))))
                break
            }
            if arg == "--help" || arg == "--version" || arg == "-v" {
                kept.append(contentsOf: arguments[index...])
                break
            }
            if arg == "-h" {
                kept.append("--help")
                kept.append(contentsOf: arguments.dropFirst(index + 1))
                break
            }
            if let value = consume("--host", "-H", arg, arguments, &index) {
                host = value
                continue
            }
            if let value = consume("--context", "-c", arg, arguments, &index) {
                context = value
                continue
            }
            if let value = consume("--config", nil, arg, arguments, &index) {
                configDirectory = URL(fileURLWithPath: value, isDirectory: true)
                continue
            }
            if consume("--log-level", "-l", arg, arguments, &index) != nil {
                continue
            }
            if arg == "--debug" || arg == "-D" || arg == "--tls" || arg == "--tlsverify" {
                index += 1
                continue
            }
            if consume("--tlscacert", nil, arg, arguments, &index) != nil
                || consume("--tlscert", nil, arg, arguments, &index) != nil
                || consume("--tlskey", nil, arg, arguments, &index) != nil
            {
                continue
            }
            kept.append(contentsOf: arguments[index...])
            break
        }
        return kept
    }

    /// Maps `-h` to `--help` for every subcommand except `run` and `create`,
    /// where `-h` is Docker's short option for `--hostname`, and stops rewriting
    /// once `exec` reaches the container positional argument so inner command flags
    /// like `macker exec c df -h` pass through untouched.
    private static func rewriteHelpShortFlag(_ rest: [String]) -> [String] {
        let nonFlags = rest.prefix(while: { $0 != "--" }).filter { !$0.hasPrefix("-") }
        let isCreateOrRun: Bool = {
            guard let first = nonFlags.first else { return false }
            if first == "run" || first == "create" { return true }
            if first == "container", nonFlags.dropFirst().first == "run" || nonFlags.dropFirst().first == "create" {
                return true
            }
            return false
        }()
        if isCreateOrRun { return rest }

        let execSubcommandCount: Int = {
            if rest.first == "exec" { return 1 }
            if rest.count >= 2, rest[0] == "container", rest[1] == "exec" { return 2 }
            return 0
        }()
        let execValueFlags: Set<String> = ["-u", "--user", "-w", "--workdir", "-e", "--env", "--env-file", "--detach-keys"]

        var out: [String] = []
        var stop = false
        var index = 0
        while index < rest.count {
            let arg = rest[index]
            if stop {
                out.append(arg)
                index += 1
                continue
            }
            if arg == "--" {
                stop = true
                out.append(arg)
                index += 1
                continue
            }
            if execSubcommandCount > 0 {
                if index < execSubcommandCount {
                    out.append(arg)
                    index += 1
                    continue
                }
                if execValueFlags.contains(arg) {
                    out.append(arg)
                    if index + 1 < rest.count {
                        out.append(rest[index + 1])
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }
                if !arg.hasPrefix("-") {
                    // First positional argument (<container>) starts the container command tail.
                    stop = true
                    out.append(arg)
                    index += 1
                    continue
                }
            }
            out.append(arg == "-h" ? "--help" : arg)
            index += 1
        }
        return out
    }

    /// Docker boolean options can omit the value. Keep the older spaced form too.
    static func rewriteNetworkBooleans(_ args: [String]) -> [String] {
        guard args.starts(with: ["network", "create"]) else { return args }
        var result = Array(args.prefix(2))
        var index = 2
        while index < args.count {
            let flag = args[index]
            if flag == "--" {
                result.append(contentsOf: args[index...])
                break
            }
            if flag == "--ipv4" || flag == "--ipv6" {
                let next = index + 1
                if next < args.count - 1, ["true", "false"].contains(args[next]) {
                    result.append("\(flag)=\(args[next])")
                    index += 2
                    continue
                }
                result.append("\(flag)=true")
            } else {
                result.append(flag)
            }
            index += 1
        }
        return result
    }

    /// Explicit targets are authoritative. Host environment overrides apply only without a target flag.
    static func socketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        if let context {
            guard host == nil else { throw CLIError.io("--host and --context cannot be used together") }
            guard !context.isEmpty else { throw CLIError.io("--context requires a name") }
            return try unixSocket(ContextStore.load(context, environment: environment).host)
        }
        if let host { return try unixSocket(host) }
        for key in ["MACKER_HOST", "DOCKER_HOST"] {
            if let value = environment[key], !value.isEmpty { return try unixSocket(value) }
        }
        if let endpoint = try ContextStore.currentEndpoint(environment: environment) {
            return try unixSocket(endpoint)
        }
        return DaemonPaths.defaultSocketPath
    }

    static func unixSocket(_ host: String) throws -> String {
        guard let path = DaemonPaths.unixSocketPath(from: host) else {
            throw CLIError.io("only unix sockets are supported (got \(host))")
        }
        return path
    }

    /// Returns the option value and advances `index` past the flag. `nil` if `arg` is not one of these flags.
    private static func consume(
        _ long: String,
        _ short: String?,
        _ arg: String,
        _ arguments: [String],
        _ index: inout Int
    ) -> String? {
        let names = [long, short].compactMap { $0 }
        for name in names {
            if arg == name {
                let next = index + 1
                guard next < arguments.count else {
                    index = arguments.count
                    return ""
                }
                index = next + 1
                return arguments[next]
            }
            let prefix = name + "="
            if arg.hasPrefix(prefix) {
                index += 1
                return String(arg.dropFirst(prefix.count))
            }
        }
        return nil
    }
}
