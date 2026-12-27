import Charts
import SwiftUI

struct ContainerStatsView: View {
    let model: DesktopModel
    let row: ResourceRow

    @State private var samples: [Sample] = []
    @State private var latest: DesktopDaemonClient.ContainerStats?
    @State private var error: String?
    @State private var previousNetwork: (rx: UInt64, tx: UInt64, at: Date)?
    @State private var previousDisk: (read: UInt64, write: UInt64, at: Date)?

    private static let historyLength = 60
    private static let twoColumnMinWidth: CGFloat = 420

    private struct Sample: Identifiable {
        let id: Int
        let cpu: Double
        let memory: Double
        let network: Double
        let disk: Double
        let pids: Double
    }

    var body: some View {
        Group {
            if !row.isRunning {
                ContainerNotRunningView(row: row, model: model)
            } else if let latest {
                statsGrid(latest)
            } else if let error {
                ContentUnavailableView {
                    Label("Stats Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                }
            } else {
                ProgressView("Loading Stats…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(row.id)-\(row.isRunning)") {
            await poll()
        }
    }

    private func statsGrid(_ latest: DesktopDaemonClient.ContainerStats) -> some View {
        let memory = ByteCountFormatter.string(fromByteCount: Int64(clamping: latest.memoryUsage), countStyle: .memory)
        let rate = samples.last?.network ?? 0
        let diskRate = samples.last?.disk ?? 0
        return GeometryReader { proxy in
            let columns = proxy.size.width < Self.twoColumnMinWidth ? 1 : 2
            ScrollView {
                VStack(spacing: 10) {
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns),
                        spacing: 10
                    ) {
                        card("CPU", value: String(format: "%.1f%%", latest.cpuPercent), samples: samples.map(\.cpu), tint: .pink)
                        card("Memory", value: memory, samples: samples.map(\.memory), tint: .blue)
                        card("Network", value: rateLabel(rate), samples: samples.map(\.network), tint: .green)
                        card("Disk", value: rateLabel(diskRate), samples: samples.map(\.disk), tint: .orange)
                        card("PIDs", value: "\(latest.pids)", samples: samples.map(\.pids), tint: .purple)
                    }
                }
                .padding(12)
            }
        }
    }

    private func card(_ title: String, value: String, samples: [Double], tint: Color) -> some View {
        let start = Self.historyLength - samples.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(value)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.callout)
            Chart {
                ForEach(Array(samples.enumerated()), id: \.offset) { item in
                    LineMark(
                        x: .value("Sample", start + item.offset),
                        y: .value(title, item.element)
                    )
                    .foregroundStyle(tint)
                    .interpolationMethod(.catmullRom)
                }
                if samples.count == 1, let value = samples.first {
                    PointMark(
                        x: .value("Sample", Self.historyLength - 1),
                        y: .value(title, value)
                    )
                    .foregroundStyle(tint)
                    .symbolSize(28)
                }
            }
            .chartXScale(domain: 0...(Self.historyLength - 1))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 88)
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func rateLabel(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "0 B/s" }
        if bytesPerSecond < 1024 {
            return "\(Int(bytesPerSecond.rounded())) B/s"
        }
        let clamped = min(bytesPerSecond, Double(Int64.max))
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.allowsNonnumericFormatting = false
        return "\(formatter.string(fromByteCount: Int64(clamped)))/s"
    }

    private func poll() async {
        samples = []
        latest = nil
        error = nil
        previousNetwork = nil
        previousDisk = nil
        guard row.isRunning else { return }
        var index = 0
        while !Task.isCancelled {
            do {
                let stats = try await model.fetchContainerStats(row.id)
                guard !Task.isCancelled else { return }
                let now = Date()
                var networkRate = 0.0
                if let previousNetwork {
                    let elapsed = max(now.timeIntervalSince(previousNetwork.at), 0.001)
                    let delta = (Double(stats.networkRx) + Double(stats.networkTx))
                        - (Double(previousNetwork.rx) + Double(previousNetwork.tx))
                    networkRate = max(0, delta / elapsed)
                }
                previousNetwork = (stats.networkRx, stats.networkTx, now)
                var diskRate = 0.0
                if let previousDisk {
                    let elapsed = max(now.timeIntervalSince(previousDisk.at), 0.001)
                    let delta = (Double(stats.diskRead) + Double(stats.diskWrite))
                        - (Double(previousDisk.read) + Double(previousDisk.write))
                    diskRate = max(0, delta / elapsed)
                }
                previousDisk = (stats.diskRead, stats.diskWrite, now)
                latest = stats
                error = nil
                samples.append(
                    Sample(
                        id: index,
                        cpu: stats.cpuPercent,
                        memory: Double(stats.memoryUsage),
                        network: networkRate,
                        disk: diskRate,
                        pids: Double(stats.pids)
                    )
                )
                if samples.count > Self.historyLength { samples.removeFirst(samples.count - Self.historyLength) }
                index += 1
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}
