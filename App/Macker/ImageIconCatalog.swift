enum ImageIconCatalog {
    static func assetName(for reference: String) -> String? {
        guard !reference.contains("@") else { return nil }
        let repository: Substring
        if let colon = reference.lastIndex(of: ":"), !reference[colon...].contains("/") {
            repository = reference[..<colon]
        } else {
            repository = reference[...]
        }

        let parts = repository.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty else { return nil }
        let registry: String
        let path: Substring
        if parts.count == 2, first.contains(".") || first.contains(":") || first == "localhost" {
            registry = first.lowercased()
            path = parts[1]
        } else {
            registry = "docker.io"
            path = repository
        }

        switch registry {
        case "docker.io", "index.docker.io", "registry-1.docker.io":
            let hubPath = path.contains("/") ? String(path) : "library/\(path)"
            if hubPath.hasPrefix("library/") {
                let name = String(hubPath.dropFirst("library/".count))
                if officialImages.contains(name) { return "ImageIcons/\(name)" }
            }
            return aliases["docker.io/\(hubPath)"].map { "ImageIcons/\($0)" }
        default:
            return aliases["\(registry)/\(path)"].map { "ImageIcons/\($0)" }
        }
    }

    private static let officialImages: Set<String> = [
        "alpine", "archlinux", "bash", "caddy", "cassandra", "clickhouse", "clojure", "composer",
        "couchdb", "dart", "debian", "docker", "drupal", "elasticsearch", "elixir", "erlang",
        "fedora", "gazebo", "gcc", "ghost", "golang", "gradle", "groovy", "haproxy", "haskell",
        "haxe", "httpd", "influxdb", "julia", "kibana", "liquibase", "logstash", "mariadb",
        "maven", "memcached", "mongo", "mysql", "nats", "neo4j", "nginx", "nim", "node", "openjdk",
        "perl", "php", "postgres", "python", "r-base", "rabbitmq", "redis", "ros", "ruby", "rust",
        "sonarqube", "spark", "swift", "tomcat", "traefik", "wordpress", "zookeeper",
    ]

    // Use exact registry and repository aliases; a shared name is not proof of provenance.
    private static let aliases = [
        "docker.io/anaconda/anaconda3": "anaconda",
        "docker.io/apache/airflow": "airflow",
        "docker.io/apache/kafka": "kafka",
        "docker.io/apache/kafka-native": "kafka",
        "docker.io/apache/spark": "spark",
        "docker.io/appwrite/appwrite": "appwrite",
        "docker.io/amazon/aws-cli": "aws-cli",
        "docker.io/bitnami/kafka": "kafka",
        "docker.io/bitnami/postgresql": "postgres",
        "docker.io/bitnami/redis": "redis",
        "docker.io/clickhouse/clickhouse-server": "clickhouse",
        "docker.io/cloudflare/cloudflared": "cloudflare",
        "docker.io/confluentinc/cp-kafka": "kafka",
        "docker.io/cypress/included": "cypress",
        "docker.io/datadog/agent": "datadog",
        "docker.io/denoland/deno": "deno",
        "docker.io/envoyproxy/envoy": "envoy",
        "docker.io/gitlab/gitlab-ce": "gitlab",
        "docker.io/gitlab/gitlab-ee": "gitlab",
        "docker.io/gitlab/gitlab-runner": "gitlab",
        "docker.io/grafana/grafana": "grafana",
        "docker.io/hashicorp/consul": "consul",
        "docker.io/hashicorp/packer": "packer",
        "docker.io/hashicorp/terraform": "terraform",
        "docker.io/hashicorp/vault": "vault",
        "docker.io/jaegertracing/all-in-one": "jaeger",
        "docker.io/jenkins/jenkins": "jenkins",
        "docker.io/library/centos": "centos",
        "docker.io/minio/minio": "minio",
        "docker.io/n8nio/n8n": "n8n",
        "docker.io/nixos/nix": "nixos",
        "docker.io/nvidia/cuda": "cuda",
        "docker.io/otel/opentelemetry-collector": "opentelemetry",
        "docker.io/oven/bun": "bun",
        "docker.io/portainer/portainer-ce": "portainer",
        "docker.io/portainer/portainer-ee": "portainer",
        "docker.io/prom/prometheus": "prometheus",
        "docker.io/pytorch/pytorch": "pytorch",
        "docker.io/rancher/k3s": "k3s",
        "docker.io/rancher/rancher": "rancher",
        "docker.io/selenium/standalone-chrome": "selenium",
        "docker.io/selenium/standalone-firefox": "selenium",
        "docker.io/splunk/splunk": "splunk",
        "docker.io/supabase/postgres": "supabase",
        "docker.io/swaggerapi/swagger-ui": "swagger",
        "docker.io/tensorflow/tensorflow": "tensorflow",
        "docker.io/valkey/valkey": "valkey",
        "docker.io/weblate/weblate": "weblate",
        "docker.elastic.co/elasticsearch/elasticsearch": "elasticsearch",
        "docker.elastic.co/kibana/kibana": "kibana",
        "docker.elastic.co/logstash/logstash": "logstash",
        "ghcr.io/openclaw/openclaw": "openclaw",
        "mcr.microsoft.com/dotnet/aspnet": "dotnet",
        "mcr.microsoft.com/dotnet/runtime": "dotnet",
        "mcr.microsoft.com/dotnet/runtime-deps": "dotnet",
        "mcr.microsoft.com/dotnet/sdk": "dotnet",
        "mcr.microsoft.com/mssql/server": "mssql",
        "mcr.microsoft.com/playwright": "playwright",
        "mcr.microsoft.com/powershell": "powershell",
        "quay.io/argoproj/argocd": "argocd",
        "quay.io/minio/minio": "minio",
    ]
}
