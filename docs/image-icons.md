# Desktop image icon assets

SVGs in [`ImageIcons`](../App/Macker/Assets.xcassets/ImageIcons) are available under
`ImageIcons/<asset>`. [ImageIconCatalog](../App/Macker/ImageIconCatalog.swift)
maps the row's first reference to an icon by normalized registry and repository,
ignoring the tag. Unrecognized repositories get the generic icon; a matching
basename alone is not enough.

For an icon with two variants, use one image set with an Any Appearance image
for light backgrounds and a Dark appearance override for dark backgrounds.
Choose the slot from the artwork contrast rather than the supplied filename:
for MinIO and Rust, the `-dark.svg` source has dark artwork, while Kafka's
`kafka-dark.svg` has white artwork. The asset name stays the same in both appearances.

The starting point was [Docker Official Images](https://github.com/docker-library/official-images/tree/ae8c0de/library),
plus widely used project or vendor images with matching artwork in the supplied collections.
Supplemental artwork, including Alpine Linux, was supplied separately from the two collections.

The source column records the supplied filename or the upstream icon page.
Notices for the web-sourced icons are bundled in
[ImageIconNotices.txt](../App/Macker/ImageIconNotices.txt). The original input
folders did not include license or attribution files. Verify artwork rights and
brand guidelines before publishing or distributing the bundle.

## Docker Official Images

| Asset | Supplied SVG |
| --- | --- |
| `alpine` | `alpine-linux.svg` |
| `archlinux` | `svg_1/Arch-Linux.svg` |
| `bash` | `svg_2/bash.svg` |
| `caddy` | `caddy.svg` |
| `cassandra` | `svg_1/Apache-Cassandra.svg` |
| `clickhouse` | `svg_1/clickhouse.svg` |
| `clojure` | `svg_2/clojure.svg` |
| `composer` | `svg_1/Composer.svg` |
| `couchdb` | `svg_1/CouchDB.svg` |
| `dart` | `svg_2/dart.svg` |
| `debian` | `svg_1/Debian.svg` |
| `docker` | `svg_2/docker.svg` |
| `drupal` | `svg_1/Drupal.svg` |
| `elasticsearch` | `svg_1/Elastic-Search.svg` |
| `elixir` | `svg_2/elixir.svg` |
| `erlang` | `svg_2/erlang.svg` |
| `fedora` | `svg_1/Fedora.svg` |
| `gazebo` | `svg_1/Gazebo.svg` |
| `gcc` | `svg_1/GCC.svg` |
| `ghost` | [Dashboard Icons](https://dashboardicons.com/icons/ghost): `ghost.png` (Any), `ghost-light.png` (Dark) |
| `golang` | `svg_2/go.svg` |
| `gradle` | [Simple Icons via Dashboard Icons](https://dashboardicons.com/icons/external/simpleicons/gradle): `gradle.svg` with appearance-specific fills |
| `groovy` | `svg_1/Apache-Groovy.svg` |
| `haproxy` | `haproxy.svg` |
| `haskell` | `svg_2/haskell.svg` |
| `haxe` | `svg_1/Haxe.svg` |
| `httpd` | `svg_1/Apache.svg` |
| `influxdb` | [selfh.st via Dashboard Icons](https://dashboardicons.com/icons/external/selfhst/influxdb): `influxdb-dark.svg` (Any), `influxdb-light.svg` (Dark) |
| `julia` | `svg_1/Julia.svg` |
| `kibana` | `svg_2/kibana.svg` |
| `liquibase` | `svg_1/Liquibase.svg` |
| `logstash` | `svg_1/Logstash.svg` |
| `mariadb` | `svg_1/mariadb.svg` |
| `maven` | `svg_1/Apache-Maven.svg` |
| `memcached` | `memcached.svg` |
| `mongo` | `svg_2/mongodb.svg` |
| `mysql` | `svg_2/mysql.svg` |
| `nats` | `natsdotio.svg` |
| `neo4j` | `svg_1/New4j.svg` |
| `nginx` | `svg_1/NGINX.svg` |
| `nim` | `svg_2/nim.svg` |
| `node` | `svg_1/nodejs.svg` |
| `openjdk` | `svg_2/java.svg` |
| `perl` | `svg_1/Perl.svg` |
| `php` | `svg_1/PHP.svg` |
| `postgres` | `svg_1/postgresql.svg` |
| `python` | `svg_2/python.svg` |
| `r-base` | `svg_1/r.svg` |
| `rabbitmq` | `svg_1/RabbitMQ.svg` |
| `redis` | `svg_2/redis.svg` |
| `ros` | `svg_1/Robot-Operating-System-(ROS).svg` |
| `ruby` | `svg_2/ruby.svg` |
| `rust` | `svg_1/rust-dark.svg` (Any), `svg_1/rust-light.svg` (Dark) |
| `sonarqube` | `svg_1/SonarQube.svg` |
| `spark` | `svg_1/Apache-Spark.svg` |
| `swift` | `svg_2/swift.svg` |
| `tomcat` | `svg_1/Apache-Tomcat.svg` |
| `traefik` | `svg_1/Traefik-Proxy.svg` |
| `ubuntu` | `svg_2/ubuntu.svg` |
| `wordpress` | `svg_2/wordpress.svg` |
| `zookeeper` | `zookeeper.svg` |

## Project and vendor images

| Asset | Supplied SVG |
| --- | --- |
| `airflow` | `svg_1/Apache-Airflow.svg` |
| `anaconda` | `svg_1/Anaconda.svg` |
| `appwrite` | `svg_2/appwrite.svg` |
| `argocd` | `svg_1/Argo-CD.svg` |
| `aws-cli` | `svg_2/aws.svg` |
| `azure-cli` | `svg_2/azure.svg` |
| `bitnami` | `svg_1/bitnami.svg` |
| `bun` | `svg_1/bunjs.svg` |
| `centos` | `svg_1/CentOS.svg` |
| `cloudflare` | `svg_2/cloudflare.svg` |
| `consul` | `svg_1/Consul.svg` |
| `cuda` | `svg_1/nvidia.svg` |
| `cypress` | `svg_2/cypress.svg` |
| `datadog` | `svg_1/datadog.svg` |
| `deno` | `svg_2/deno.svg` |
| `dotnet` | `svg_1/.NET.svg` |
| `envoy` | `svg_1/Envoy.svg` |
| `gatling` | `svg_1/Gatling.svg` |
| `git` | `svg_2/git.svg` |
| `gitlab` | `svg_2/gitlab.svg` |
| `grafana` | `svg_2/grafana.svg` |
| `helm` | `svg_1/Helm.svg` |
| `hugo` | `svg_1/Hugo.svg` |
| `jaeger` | `svg_1/Jaeger-Tracing.svg` |
| `jekyll` | `svg_1/Jekyll.svg` |
| `jenkins` | `svg_2/jenkins.svg` |
| `jupyter` | `svg_1/Jupyter.svg` |
| `k3s` | `svg_1/K3s.svg` |
| `k6` | `svg_1/k6.svg` |
| `kafka` | [Dashboard Icons](https://dashboardicons.com/icons/kafka): `kafka-light.svg` (Any), `kafka-dark.svg` (Dark) |
| `kotlin` | `svg_2/kotlin.svg` |
| `kubernetes` | `svg_2/kubernetes.svg` |
| `lua` | `svg_2/lua.svg` |
| `minio` | `minio-dark.svg` (Any), `minio-light.svg` (Dark) |
| `mssql` | `svg_1/microsoft-sql-server-2.svg` |
| `n8n` | `svg_1/n8n.svg` |
| `nixos` | `svg_1/NixOS.svg` |
| `ocaml` | `svg_2/ocaml.svg` |
| `openclaw` | `svg_1/openclaw.svg` |
| `opensuse` | `svg_1/openSUSE.svg` |
| `opentelemetry` | `svg_1/OpenTelemetry.svg` |
| `packer` | `svg_1/Packer.svg` |
| `playwright` | `svg_1/playwright.svg` |
| `podman` | `svg_1/Podman.svg` |
| `portainer` | `svg_1/Portainer.svg` |
| `powershell` | `svg_2/powershell.svg` |
| `prometheus` | `svg_1/Prometheus.svg` |
| `pytorch` | `svg_2/pytorch.svg` |
| `rancher` | `svg_1/Rancher.svg` |
| `redhat` | `svg_1/redhat.svg` |
| `rstudio` | `svg_1/RStudio.svg` |
| `selenium` | `svg_1/Selenium.svg` |
| `shopware` | `svg_2/shopware.svg` |
| `splunk` | `svg_1/Splunk.svg` |
| `supabase` | `svg_1/supabase.svg` |
| `swagger` | `svg_2/swagger.svg` |
| `tensorflow` | `svg_2/tensorflow.svg` |
| `terraform` | `svg_1/terraform.svg` |
| `tor` | `svg_1/tor.svg` |
| `valkey` | `valkey.svg` |
| `vault` | `svg_1/HashiCorp-Vault.svg` |
| `weblate` | `svg_1/Weblate.svg` |
| `yunohost` | `svg_1/Yuno-Host.svg` |
| `zig` | `svg_1/Zig.svg` |
