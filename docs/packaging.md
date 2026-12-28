# 发布打包

本文描述 Macker 正式分发采用的双产物方案（CLI tarball 与自包含 `Macker.app` DMG）。本地 debug 仍用 `make run`。命令完成度见 [cli.md](cli.md)。

## 两套包

| 包 | 用户怎么装 | 里面有什么 | 给谁 |
| --- | --- | --- | --- |
| CLI | `scripts/install.sh`（GitHub Release tarball） | `macker`、`mackerd`、`macker-helper`、`compose-tools`、`k3s-tools`、guest kernel / initfs | CI、无桌面、只要命令行 |
| App | `Macker-VERSION-darwin-arm64.dmg`（拖入 `/Applications`） | SwiftUI `Macker.app` + 同一份 `mackerd` / `macker` / `macker-helper` / `compose-tools` / `k3s-tools` / runtime | 桌面用户；内置自动拉起 `mackerd`，无需先装 CLI |

不要做成「CLI 包只有客户端、daemon 必须装 App」。headless 必须能单独跑。也不要做成两套引擎：GUI 只当 `mackerd` 的客户端（或负责把它拉起来）。

## 名字

| 角色 | 名字 | Bundle / 标识 |
| --- | --- | --- |
| CLI | `macker` | 用户打的命令；`setup` 仍可 alias `docker` |
| Daemon 进程 | `mackerd` | SPM 产品 `mackerd`（target `Daemon`） |
| GUI | `Macker.app` | `io.macker.app` |
| LaunchAgent | `io.macker.daemon` | `install.sh` 写入 `~/Library/LaunchAgents` |

不要再发 `MackerDaemon.app` 给用户。那是现在的签名壳，不是产品名。

## 只有一个 daemon

两套包装的是**同一份** `mackerd`，共用：

- socket：`~/Library/Application Support/io.macker.daemon/macker.sock`（`MACKER_HOST` / `DOCKER_HOST` / `--socket` 仍可改）
- store：同一目录下的 `content/`、`containers/`、`volumes/`、`networks/`、`runtime/`、`auth.json`

规则：

1. 机器上只听一个 `mackerd`。第二个启动发现 store 上的 `daemon.lock` 已被占用，就退出（或作为客户端附加上），不要再开一份引擎。换 `--socket` 也不能对着同一份 store 再起一个进程。
2. GUI 不链 `ContainerEngine` 跑容器；只打 Docker API（和 CLI 一样）。
3. CLI 包用 LaunchAgent 保活；App 包由 `Macker.app` 启停。两边都装时，先起来的那个占 socket，另一个只连，不要再注册第二个 Agent。
4. `macker` 二进制可以装两份（`~/.macker` 和以后的 App 里），行为必须一致，都连同一个 socket。

```
macker（CLI，`~/.macker/bin` 或 App 里的 wrapper）
        │  Docker Engine API
        ▼
mackerd ── socket / store ── 同一份
        ▲
Macker.app（菜单栏；可选：负责 spawn mackerd）
```

## 每个包带什么

两边都要带 guest **kernel + initfs**（现在的 `vmlinux` / `initfs.ext4` + `RuntimePin.json`）。`mackerd` 启动时按现有查找顺序：store → `.app` Resources → 可执行文件旁边 → `share/macker/runtime/`（`prefix/bin` 或 `prefix/libexec/macker`）。不要指望用户再跑一遍 `fetch-runtime` 才能 `run`。

| | CLI 包 | App 包 |
| --- | --- | --- |
| `mackerd` | `bin/mackerd` → `libexec/macker/mackerd` | `Macker.app/Contents/Helpers/mackerd` |
| `macker` | `bin/macker` → `libexec/macker/macker` | `Macker.app/Contents/Helpers/macker` |
| runtime | `share/macker/runtime/` | `Contents/Resources/runtime/` |
| 版本号 | `share/macker/VERSION` | `Contents/Resources/VERSION` + `Info.plist` |
| 保活 | LaunchAgent `io.macker.daemon`（`install.sh`） | `Macker.app` 自动拉起（已有外部 `mackerd` 时直接复用，退出时仅停止自身拉起的进程） |
| UI | 无 | SwiftUI |

### CLI prefix（已落地）

`VERSION=0.1.0 make dist` 打出 `dist/cli/` 和 `dist/macker-VERSION-darwin-arm64.tar.gz`：

```
bin/macker, bin/mackerd          # exec wrappers（不要改成 symlink）
libexec/macker/mackerd, macker, macker-helper, *.bundle
share/macker/runtime/            # vmlinux, initfs.ext4, RuntimePin.json
share/macker/VERSION
share/macker/mackerd.entitlements
share/macker/launchd/io.macker.daemon.plist.in
LICENSE
```

SwiftPM 通过 `Bundle.main` 找 `*.bundle`，路径跟着**调用路径**走。把 `bin/` 做成 symlink 会让 `Bundle.main` 落在 `bin/` 而找不到 bundle，所以 `bin/*` 必须是 `exec` wrapper。

预览安装（不要默认 `macker setup`）：

```bash
curl -fsSL https://raw.githubusercontent.com/macker-io/macker/main/scripts/install.sh | bash
```

装到 `~/.macker`，校验 `SHA256SUMS`，加载 LaunchAgent。源码树里 `make install PREFIX=/usr/local` 仍可用。Homebrew tap 以后再说，不要在预览期维护第二仓。

CLI 的 `macker` **不要**链进 `Macker.app` 才工作。

### Desktop App DMG（已落地）

`VERSION=0.1.0 make app-dist` 调用 `scripts/package-app.sh dist` 打出 `dist/Macker.app`、`dist/Macker-VERSION-darwin-arm64.dmg` 并更新 `dist/SHA256SUMS`：

```
Macker.app/Contents/
  MacOS/Macker
  Helpers/mackerd, macker, macker-helper, compose-tools/, k3s-tools/
  Resources/runtime/               # vmlinux, vmlinux-k3s (CI), initfs.ext4, RuntimePin.json
  Resources/VERSION, LICENSE, *-NOTICE, *-LICENSE
```

签名顺序由内到外：`Contents/Frameworks`（如有）→ `Contents/Helpers`（仅 `mackerd` 带 `Daemon.entitlements`，其余带 hardened runtime）→ `Macker.app` → `Macker-*.dmg`。

## 签名与公证

`mackerd` 需要 `com.apple.security.virtualization`（见 `Sources/Daemon/Daemon.entitlements`）。`com.apple.vm.networking` 不要声明：ad-hoc 会 SIGKILL。

分发流程：

- **从源码**：`make run` / `make dist` / `make app-dist`，默认 ad-hoc 签名。见 [develop.md](develop.md)。
- **预编译 CLI + Desktop App**：`v*` tag 触发 `.github/workflows/release-macos.yml`：
  - CLI：`scripts/package-cli.sh` + `scripts/notarize-cli.sh`（Developer ID 签 `libexec/macker`，`notarytool` 提交 zip；tar.gz 不能 staple，Gatekeeper 按 cdhash 在线查票）。
  - Desktop App：`scripts/package-app.sh` + `scripts/notarize-app.sh`（先公证并 `stapler staple` `Macker.app`，再打 `.dmg`、签名、公证并 `stapler staple` `.dmg`，支持离线过 Gatekeeper）。

本地发版（证书已在钥匙串，环境变量与 MetriX / CI 一致）：

```bash
CERT_NAME='Developer ID Application: …' \
APPLE_ID=… APPLE_TEAM_ID=… APPLE_APP_SPECIFIC_PASSWORD=… \
NOTARIZE=1 VERSION=0.1.0-alpha.1 make dist app-dist

# 或单独指定版本 / 构建号 / 临时 keychain：
CERT_NAME='Developer ID Application: …' \
APPLE_ID=… APPLE_TEAM_ID=… APPLE_APP_SPECIFIC_PASSWORD=… \
SIGNING_KEYCHAIN_PATH=/path/to/keychain-db \
NOTARIZE=1 ./scripts/package-app.sh dist --version v0.1.0-alpha.1 --build-number 42
```

CI secrets：`APPLE_CERTIFICATE_BASE64`、`APPLE_CERTIFICATE_PASSWORD`、`APPLE_CERT_NAME`、`APPLE_ID`、`APPLE_TEAM_ID`、`APPLE_APP_SPECIFIC_PASSWORD`；可选 `KEYCHAIN_PASSWORD`、`NOTARIZE_TIMEOUT`（默认 `15m`）、`BUILD_NUMBER`（默认 `git rev-list --count HEAD`）。

## 不采用的做法

- **GUI 再嵌一套 MicroVM 引擎。** 状态会和 CLI 分裂。
- **CLI 包不带 `mackerd`，强制装 App。** CI / 无显示器过不去。
- **两套 LaunchAgent。** socket 打架。
- **把现在的 `MackerDaemon.app` 当 GUI 发布。** 用户会在 /Applications 里看到一个不出现在 Dock 里的 daemon 壳。
- **CLI 的 `macker` 硬编码 App bundle 路径。**
- **预览期维护 Homebrew tap 第二仓。** 用 `install.sh` 即可。

## 和当前脚本的关系

| 现在 | 以后 |
| --- | --- |
| SPM 产品 `mackerd`（target `Daemon`） | debug 的 `make run` 已走这个名字 |
| `make cli` / `dist` → `dist/cli` + tarball | Developer ID + 公证后同一份 tarball 给 `install.sh` |
| `dist/MackerDaemon.app` + `LSUIElement` | 不要发给用户；需要 `.app` 壳签名时放进 prefix 私有目录，或只用于 cask 的 helper |
| `package.sh` 一份 `.app` | 第二份产物：`Macker.app` |
| `pkgbuild` → `/Applications` | CLI `.pkg` 装 prefix + LaunchAgent；App 走 cask / 独立 `.pkg` |
| `App/Macker.xcodeproj` 单独 Archive | 打进 App 包；版本号和 `mackerd` 同一 `VERSION` |

`scripts/package-cli.sh` 打 CLI prefix。`package.sh` 仍是现在的签名壳，按上表拆 App，不要另起一套无关的打包。

## 实现顺序

1. ~~SPM 产品 `App` 改名为 `mackerd`；Makefile / `sign-app.sh` / `package.sh` 跟着改~~
2. ~~定 CLI prefix 布局（bin / libexec / runtime / LaunchAgent plist）~~
3. `Macker.app`：菜单栏启停、连已有 socket、把内置 `macker` 链到 PATH；不内嵌引擎
4. 同一 `VERSION` 打出 CLI 产物和 App；Developer ID + 公证
5. 需要 `brew upgrade` 再考虑独立 `homebrew-macker` tap；预览不建
