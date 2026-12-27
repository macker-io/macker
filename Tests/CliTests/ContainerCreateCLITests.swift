import Foundation
import Testing
@testable import CliCore

struct ContainerCreateCLITests {
    @Test func encodeRequestForwardsPlatformWithContainerName() throws {
        let options = try ContainerCreateOptions.parse(["--name", "foreign", "--platform", "linux/amd64", "alpine"])
        let request = try Create.encodeRequest(options, autoRemove: false)
        let parts = try #require(URLComponents(string: request.path))
        #expect(parts.queryItems == [URLQueryItem(name: "name", value: "foreign"), URLQueryItem(name: "platform", value: "linux/amd64")])
    }

    @Test func encodeRequestMapsFlagsToCreateBody() throws {
        let options = try ContainerCreateOptions.parse([
            "--name", "web",
            "-p", "8080:80",
            "--cpus", "1.5",
            "--memory", "128m",
            "--restart", "always",
            "--health-cmd", "true",
            "--health-interval", "1s",
            "--health-retries", "2",
            "--add-host", "db:10.0.0.2",
            "--label", "env=prod",
            "alpine",
            "echo",
            "hi",
        ])
        let encoded = try Create.encodeRequest(options, autoRemove: false)
        #expect(encoded.path == "/containers/create?name=web")

        let body = try jsonObject(encoded.body)
        #expect(body["Image"] as? String == "alpine")
        #expect(body["Cmd"] as? [String] == ["echo", "hi"])
        let labels = body["Labels"] as? [String: String]
        #expect(labels?["env"] == "prod")

        let host = try jsonObject(body["HostConfig"])
        #expect(host["AutoRemove"] == nil)
        #expect(int64(host["NanoCpus"]) == Int64(1_500_000_000))
        #expect(int64(host["Memory"]) == Int64(128) * 1_048_576)
        #expect(host["ExtraHosts"] as? [String] == ["db:10.0.0.2"])
        let restart = try jsonObject(host["RestartPolicy"])
        #expect(restart["Name"] as? String == "always")
        let bindings = try jsonObject(host["PortBindings"])
        let published = bindings["80/tcp"] as? [[String: String]]
        #expect(published?.first?["HostPort"] == "8080")

        let health = try jsonObject(body["Healthcheck"])
        #expect(health["Test"] as? [String] == ["CMD-SHELL", "true"])
        #expect(int64(health["Interval"]) == Int64(1_000_000_000))
        #expect(int64(health["Retries"]) == 2)
    }

    @Test func encodeRuntimeOptionsWithoutReplacingHostConfig() throws {
        let options = try ContainerCreateOptions.parse([
            "--sysctl", "net.ipv4.ip_forward=1", "--ulimit", "nofile=64:128",
            "--security-opt", "no-new-privileges", "--cap-add", "NET_ADMIN", "alpine",
        ])
        let encoded = try Create.encodeRequest(options, autoRemove: true)
        let host = try jsonObject(try jsonObject(encoded.body)["HostConfig"])
        let limit = try #require((host["Ulimits"] as? [[String: Any]])?.first)
        #expect(limit["Name"] as? String == "nofile")
        #expect(int64(limit["Soft"]) == 64 && int64(limit["Hard"]) == 128)
        #expect(host["Sysctls"] as? [String: String] == ["net.ipv4.ip_forward": "1"])
        #expect(host["SecurityOpt"] as? [String] == ["no-new-privileges"])
        #expect(host["CapAdd"] as? [String] == ["NET_ADMIN"])
        #expect(host["AutoRemove"] as? Bool == true)
    }

    @Test func encodeRequestSetsAutoRemoveWithoutRestart() throws {
        let encoded = try Create.encodeRequest(
            ContainerCreateOptions.parse(["alpine"]),
            autoRemove: true
        )
        let host = try jsonObject(try jsonObject(encoded.body)["HostConfig"])
        #expect(host["AutoRemove"] as? Bool == true)
    }

    @Test func encodeRequestEncodesIPv6AndRejectsConflicts() throws {
        let encoded = try Create.encodeRequest(
            ContainerCreateOptions.parse(["--network", "v6net", "--ip6", "fd00:29::42", "alpine"]),
            autoRemove: false
        )
        let root = try jsonObject(encoded.body)
        let endpoints = try jsonObject(try jsonObject(root["NetworkingConfig"])["EndpointsConfig"])
        let endpoint = try jsonObject(endpoints["v6net"])
        let ipam = try jsonObject(endpoint["IPAMConfig"])
        #expect(ipam["IPv6Address"] as? String == "fd00:29::42")

        expectCLIError("Conflicting options: --restart and --rm") {
            _ = try Create.encodeRequest(
                ContainerCreateOptions.parse(["--restart", "always", "alpine"]),
                autoRemove: true
            )
        }
        expectCLIError("invalid --pull value") {
            _ = try Create.encodeRequest(
                ContainerCreateOptions.parse(["--pull", "sometimes", "alpine"]),
                autoRemove: false
            )
        }
    }

    @Test func encodeRequestMapsNetworkMountDnsEnvAndExpose() throws {
        let encoded = try Create.encodeRequest(
            ContainerCreateOptions.parse([
                "--network", "bridge",
                "--dns", "1.1.1.1",
                "--env", "FOO=bar",
                "--expose", "443",
                "-v", "/tmp/data:/data",
                "--mount", "type=bind,source=/tmp/src,target=/mnt,readonly",
                "alpine",
            ]),
            autoRemove: false
        )
        let body = try jsonObject(encoded.body)
        #expect(body["Env"] as? [String] == ["FOO=bar"])
        let exposed = try jsonObject(body["ExposedPorts"])
        #expect(exposed["443/tcp"] != nil)

        let host = try jsonObject(body["HostConfig"])
        #expect(host["NetworkMode"] as? String == "bridge")
        #expect(host["Dns"] as? [String] == ["1.1.1.1"])
        #expect(host["Binds"] as? [String] == ["/tmp/data:/data"])
        let mounts = host["Mounts"] as? [[String: Any]]
        #expect(mounts?.contains { ($0["Type"] as? String) == "bind" && ($0["Target"] as? String) == "/mnt" && ($0["ReadOnly"] as? Bool) == true } == true)

        let networks = try jsonObject(try jsonObject(body["NetworkingConfig"])["EndpointsConfig"])
        #expect(networks["bridge"] != nil)
    }

    @Test func encodeRequestSplitsAnonymousVolumesFromBindsAndRejectsRelativeDestination() throws {
        let encoded = try Create.encodeRequest(
            ContainerCreateOptions.parse([
                "-v", "/cache",
                "-v", "named:/data",
                "-v", "/host/dir:/container/dir:ro",
                "--mount", "type=volume,target=/anon-mount",
                "alpine",
            ]),
            autoRemove: false
        )
        let body = try jsonObject(encoded.body)
        let volumes = try jsonObject(body["Volumes"])
        #expect(volumes.keys.sorted() == ["/cache"])
        #expect(volumes["/cache"] != nil)

        let host = try jsonObject(body["HostConfig"])
        #expect(host["Binds"] as? [String] == ["named:/data", "/host/dir:/container/dir:ro"])
        let mounts = host["Mounts"] as? [[String: Any]]
        #expect(mounts?.contains { ($0["Type"] as? String) == "volume" && ($0["Target"] as? String) == "/anon-mount" } == true)

        let anonymousOnly = try Create.encodeRequest(
            ContainerCreateOptions.parse(["-v", "/cache", "alpine"]),
            autoRemove: false
        )
        let anonymousHost = try jsonObject(try jsonObject(anonymousOnly.body)["HostConfig"])
        #expect(anonymousHost["Binds"] == nil)
        #expect(try jsonObject(try jsonObject(anonymousOnly.body)["Volumes"])["/cache"] != nil)

        // Whitespace in paths is preserved verbatim (no trim).
        let spaced = try Create.encodeRequest(
            ContainerCreateOptions.parse([
                "-v", "/cache ",
                "-v", "/tmp/data :/data",
                "alpine",
            ]),
            autoRemove: false
        )
        let spacedBody = try jsonObject(spaced.body)
        #expect(try jsonObject(spacedBody["Volumes"])["/cache "] != nil)
        #expect(try jsonObject(spacedBody["HostConfig"])["Binds"] as? [String] == ["/tmp/data :/data"])

        expectCLIError("invalid volume specification") {
            _ = try Create.encodeRequest(
                ContainerCreateOptions.parse(["-v", "cache", "alpine"]),
                autoRemove: false
            )
        }
        expectCLIError("invalid volume specification") {
            _ = try Create.encodeRequest(
                ContainerCreateOptions.parse(["-v", "relative/path", "alpine"]),
                autoRemove: false
            )
        }
    }

    @Test func runStreamsHonorAttachAndInteractive() {
        #expect(Run.streams(attach: [], interactive: false) == (false, true, true))
        #expect(Run.streams(attach: [], interactive: true) == (true, true, true))
        #expect(Run.streams(attach: ["stdin", "stdout"], interactive: false) == (true, true, false))
        #expect(Run.streams(attach: ["i", "e"], interactive: false) == (true, false, true))
    }

    @Test func globalBooleanFlagsDoNotLoopAndExecPreservesInnerDashH() {
        let debugArgs = DockerGlobalFlags.install(from: ["macker", "--debug", "-D", "--tls", "--tlsverify", "ps"])
        #expect(debugArgs == ["macker", "ps"])

        let execArgs = DockerGlobalFlags.install(from: ["macker", "exec", "-u", "root", "mybox", "df", "-h"])
        #expect(execArgs == ["macker", "exec", "-u", "root", "mybox", "df", "-h"])

        let execHelp = DockerGlobalFlags.install(from: ["macker", "exec", "-h"])
        #expect(execHelp == ["macker", "exec", "--help"])
    }

    @Test func encodeRequestPreservesTmpfsOptionsAndAllowsDuplicateTargets() throws {
        let options = try ContainerCreateOptions.parse([
            "--tmpfs", "/run:rw,size=64m",
            "--tmpfs", "/run:noexec",
            "alpine",
        ])
        let encoded = try Create.encodeRequest(options, autoRemove: false)
        let json = try #require(try JSONSerialization.jsonObject(with: encoded.body) as? [String: Any])
        let host = try #require(json["HostConfig"] as? [String: Any])
        let tmpfs = try #require(host["Tmpfs"] as? [String: String])
        #expect(tmpfs == ["/run": "noexec"])
    }
}
