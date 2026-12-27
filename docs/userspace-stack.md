# 进程内用户态转发

当前 `bridge` 的 virtio-net 在用户态网关处理：同网 L3 / ARP / DNS / ping 网关已经在 `BridgeDataplane` 里。离开网关的流量（出网、无 helper 时的 `-p`）走进程内 `GatewaySwiftTCP`：SwiftTCP 当 guest TCP/UDP 对端，再用 `NWConnection` 出站。整体模型见 [networking.md](networking.md)。命令完成度见 [cli.md](cli.md)。

SwiftTCP 是独立 Swift 包，不 vendoring 进 macker。协议栈、拥塞控制、零拷贝缓冲在那个库里演进；macker 只保留网关胶水（`GatewaySwiftTCP`：virtio 包 ↔ 栈 ↔ Mac socket）。

## 产品目标

1. **不影响 Clash / Surge 等本机代理。** 不装默认路由，不抢 `pf`，不另起一张和 Clash TUN 对打的 utun。
2. **行为尽量接近 Docker on Linux。** 每网真实网关（默认 `172.17.0.1`）、guest TCP 对着真实对端、网关 IP 能打到宿主机、容器可设 `HTTP_PROXY=http://<网关>:7890`（需代理 allow-lan）。
3. **吞吐可优化。** 用户态 socket 出网可以换引擎或改胶水；不把「终结 guest TCP」写成死约束。

「容器流量自动进 Clash TUN、按域名分流」是另一条产品，和 Docker Linux 相反，不写进本文件。

## 要解决什么

| 能力 | 状态 | 说明 |
| --- | --- | --- |
| 出网 TCP/UDP | SwiftTCP 当 guest 对端，本机 `NWConnection` 出站 | **当前实现**，不是产品约束 |
| `-p` | helper 就绪：`PortPublisher` → 容器 IP → utun；否则 localhost SwiftTCP relay | 无 helper 时 |
| 出网 ICMP echo | Mac `IPPROTO_ICMP` socket | `ping 8.8.8.8`；其它 ICMP 仍丢 |
| 同网、ARP、网关 DNS、`--internal` | 已在 dataplane | 控制面语义保留 |
| 本机 → 容器 IP | 可选 utun + helper | 不是出网 NAT |
| 容器 → 网关端口（宿主机代理） | 有 helper 时走 utun；无 helper 时非 DNS/ICMP 仍可能丢 | 应对齐 `docker0` |

`host` 网络继续 vmnet + `PortPublisher`，不走这条。

## 当前路径

```
guest eth0 ── virtio ── BridgeDataplane（同网 L3、ARP、ICMP 网关、DNS）
                              │
                              │ off-link TCP/UDP
                              ▼
                         GatewaySwiftTCP
                              │  SwiftTCP 当 guest 的 TCP 对端（现状）
                              │  本机 NWConnection 出站
                              ▼
                         本机协议栈 / 外网
```

`NetworkGateway.ensureForwarder()` 创建 `GatewaySwiftTCP`。NAT / `-p` / 本机 socket 映射留在 forwarder 里。IPAM、`network connect`、单块 `eth0` 不随换引擎而改。

DNS 递归（容器问该网网关，例如 `172.17.0.1`）继续在 dataplane / `forwardDNS`。默认上游跟 macOS `State:/Network/Global/DNS`（Clash/Surge 常见 `127.0.0.1`）；没有系统 DNS 时才用 `1.1.1.1` / `8.8.8.8`。`--dns` 仍覆盖。

## 硬约束（保留）

- **出网默认不上 `pf`、不抢默认路由。** Clash / Surge 增强模式自己占 utun 和路由。macker 再做 MASQUERADE 会分流、环路或把宿主机代理打挂。
- **utun 只做本机 → 容器网段**（各网 `.1` + 子网路由）。不是出网 NAT，不装 `pf`。
- **同网 L3、`--internal`、嵌入式容器名 DNS、单 `eth0` + `network connect` 加 `/32`。** 换出网引擎不应拆掉这些。MicroVM 不能热插 virtio-net，所以多网不能改成「每网一块 NIC」。

## 不是约束（已放松）

- **「出网必须 SwiftTCP 终结 TCP」。** 那是换掉 lwIP 时的实现。目标 1 只要求出网仍走本机 socket（不抢 `pf`）。目标 2 更需要 **包 NAT**：guest 拥塞控制对着真实对端，ICMP 才有意义。假 ACK / 中间盒不是 Docker Linux 行为。
- **「冻结 guest 网关地址模型」。** 每网真实 `.1` 已经落地；不要再引入网段外的隐藏网关。冻的是同网 L3 和 IPAM，不是某个常量 IP。
- **「第一期不能有第二条 dataplane」。** 胶水挖尽之后，off-link 整帧可以交给别的后端（仍走本机 socket，不上 `pf`）。那是新分界，不是把 lwIP 请回来。
- **「因为 host 已经是 vmnet，bridge 就不能碰 vmnet」。** 不用 vmnet 当整张 bridge，是因为 Docker IPAM、`--internal`、`connect` 加在同一块 `eth0` 上。不是因为 Clash，也不是因为 host 占用了 vmnet。

## 仍不采用

- **默认 utun + `pf` 当出网 dataplane。** 违反目标 1。
- **再链一份 C 用户态栈（lwIP 等）。** 现有出网引擎是 SwiftTCP；要换就换语义（包 NAT）或换胶水，不叠第二份栈。
- **gvproxy / netstack sidecar 当默认。** 多一个 Go 进程，Clash/Docker 语义并不比进程内栈更好。
- **把整张 bridge 换成共享 vmnet。** 先伤 `network connect` / `--internal` / 自选网段，对 Clash 也没有清晰收益。

## 转发引擎：问题在哪

热路径（出网）今天是代理三明治，不是转发：

```
virtio recv → Data 拷贝 → enqueue + Task
  → IPDemuxer → TCPEventLoop actor
  → onData → NWConnection.send(.idempotent)   // 几乎无反压
  ← receive(256KB) → Task → stream.send → 再封 IP → sendmsg
```

同网 / utun 进站不走 SwiftTCP，但 `sendmsg` / `writev` 带 `MSG_DONTWAIT` 且忽略 `EAGAIN`，满了就丢，TCP 靠重传，测吞吐会偏慢且不稳。

单测门槛约 200 Mbps，且不经过 VZ。真实 iperf 应以路径分开看：同网、出网、有/无 helper 的 `-p`、`curl 容器IP`、对照 `--network host`。

## 分阶段（吞吐）

1. **胶水（macker，优先）。** 不改 TCP 语义，先让现有代理可测、可反压。
   - virtio 缓冲进 `PacketBuffer`，热路径去掉 `Data(packet)`
   - 收包线程直接 `ingestBatch`，去掉每批一个 `Task`
   - `HostTCPBridge` 按窗口反压；禁止 `.idempotent` 无界发送
   - `sendmsg` / utun `writev` 处理 `EAGAIN`（可写再发）
   - 出网 MSS 与 virtio MTU 对齐，或对大流不要 `TCP_NODELAY`
2. **协议与窗口（SwiftTCP 库）。** 真实容器 iperf 对照后再改 CUBIC / 窗口 / 多 loop。单流仍从每容器一条 `DispatchQueue` 进来，多 loop 对单流帮助有限。
3. **若胶水后仍不够：出网改包 NAT。** off-link 只改源 IP/校验和，从本机 socket 送出；guest TCP 对着真实对端。仍不上 `pf`。ICMP 可以做。guest 看到真实 RTT，不再本地假 ACK。用户态仍要处理每个报文，胶水差时可能不如做好的代理。
4. **第二条 dataplane 仍是退路。** 只覆盖 off-link；同网 / DNS / `--internal` 留在 `BridgeDataplane`。

第 1 步对现有功能几乎无害。第 3 步改变 TCP 中间盒语义，和目标 2 更齐，但要回归 Clash TUN 是否把 mackerd 当一个进程处理。
