// Synthetic data for screenshots and CI snapshot tests (no real projects or paths).
// SPDX-License-Identifier: MIT
import HeavyCore
import Foundation

enum Demo {
    static func snapshot(now: Double = Date().timeIntervalSince1970, queued: Bool = false, memory: Bool = false) -> Snapshot {
        func wave(_ t: Double, _ base: Double, _ amp: Double, _ period: Double, _ phase: Double = 0) -> Double {
            base + amp * sin((t + phase) / period * 2 * .pi) + amp * 0.35 * sin((t + phase) / (period / 3.7) * 2 * .pi)
        }
        let machine: [[Double]] = stride(from: now - 1800, through: now, by: 6).map { (t: Double) -> [Double] in
            let cpu: Double = max(0.5, wave(t, 8.5, 3, 600))
            let mem: Double = max(30, wave(t, 58, 4, 900, 120))
            let queued: Double = max(0, wave(t, 0.4, 1.6, 420, 60).rounded())
            return [t, cpu, mem, queued]
        }
        func task(_ pid: Int, _ project: String, _ cmd: String, age: Double, cpu: Double, rss: Double) -> Task {
            let phase = Double(pid)
            let samples: [[Double]] = stride(from: now - age, through: now, by: 5).map { (t: Double) -> [Double] in
                let c: Double = max(0, wave(t, cpu, cpu * 0.25, 90, phase))
                let ramp: Double = min(1, (t - now + age + 30) / 120)
                let r: Double = max(60 * 1024, wave(t, rss, rss * 0.08, 240, phase) * ramp)
                return [t, c, r]
            }
            return Task(key: "\(pid)-\(Int(now - age))", pid: pid, project: project, cmd: cmd, cwd: "/tmp/\(project)", since: now - age,
                        cpu: samples.last?[1] ?? cpu, rss: samples.last?[2] ?? rss, samples: samples)
        }
        let wip = [
            task(41210, "web-app", "pnpm vitest run", age: 312, cpu: 380, rss: 2.6 * 1024 * 1024),
            task(41388, "api-server", "pnpm tsc --noEmit", age: 74, cpu: 160, rss: 1.4 * 1024 * 1024),
            task(41402, "mobile", "xcodebuild test -scheme App", age: 1260, cpu: 520, rss: 3.8 * 1024 * 1024),
        ]
        let queue = queued ? [
            Waiting(pid: 41477, project: "design-system", cmd: "pnpm build", cwd: "/tmp/design-system", since: now - 42),
            Waiting(pid: 41490, project: "web-app", cmd: "npx playwright test", cwd: "/tmp/web-app", since: now - 18),
        ] : []
        let usage = [
            Usage(project: "mobile", core_hours: 3.4, peak_rss: 4.1 * 1024 * 1024, runs: 38, wait_total: 38 * 6, wait_max: 41, missed: 0),
            Usage(project: "web-app", core_hours: 2.1, peak_rss: 3.0 * 1024 * 1024, runs: 212, wait_total: 212 * 3, wait_max: 55, missed: 4),
            Usage(project: "api-server", core_hours: 1.2, peak_rss: 1.8 * 1024 * 1024, runs: 140, wait_total: 140 * 2, wait_max: 23, missed: 1),
            Usage(project: "design-system", core_hours: 0.6, peak_rss: 1.1 * 1024 * 1024, runs: 31, wait_total: 31 * 5, wait_max: 47, missed: 0),
            Usage(project: "docs-site", core_hours: 0.2, peak_rss: 0.7 * 1024 * 1024, runs: 12, wait_total: 12, wait_max: 4, missed: 2),
        ]
        let busy = machine.last?[1] ?? 8
        return Snapshot(now: now, ncpu: 16, busy: busy, free: 61, limit: 12, cap: 8, min_free: 25,
                        level: queued ? "queued" : "ok",
                        title: queued ? L("Queued") : L("Ready"),
                        detail: memory ? L("Memory pressure") + LF(" · %@", "fseventsd 11.6 GB") : queued ? L("CPU busy") : LF("%.1f cores free", 12 - busy),
                        memHog: memory ? "fseventsd 11.6 GB" : nil,
                        warn: queued, oldest_wait: queued ? 42 : 0, warm_cores: 0, warm_secs: 10, warm_per_job: 2,
                        machine: machine, stats: Stats(starts: 46, fails: 2, wait_median: 2, wait_max: 41),
                        wip: wip, queue: queue, usage: usage)
    }

    /// Synthetic 24-hour detail for a demo project (seeded, so snapshots are stable)
    static func usageDetail(_ project: String, now: Double = Date().timeIntervalSince1970) -> UsageDetail {
        struct Tool { let cmd: String; let weight: Double; let dur: ClosedRange<Double>; let cores: ClosedRange<Double>; let gb: ClosedRange<Double> }
        let tools = [
            Tool(cmd: "git diff", weight: 30, dur: 0.4...2.5, cores: 0.3...0.9, gb: 0.05...0.15),
            Tool(cmd: "prettier --check", weight: 15, dur: 2...9, cores: 0.8...2, gb: 0.1...0.3),
            Tool(cmd: "pnpm lint", weight: 10, dur: 10...55, cores: 2...4, gb: 0.5...1.2),
            Tool(cmd: "tsc --noEmit", weight: 12, dur: 14...80, cores: 1...2, gb: 1...2.6),
            Tool(cmd: "pnpm test", weight: 14, dur: 25...260, cores: 4...9, gb: 1...3.2),
            Tool(cmd: "pnpm build", weight: 6, dur: 60...420, cores: 3...7, gb: 2...5.2),
            Tool(cmd: "pnpm install", weight: 5, dur: 8...150, cores: 1...3, gb: 0.4...1.1),
        ]
        let seed = project.unicodeScalars.reduce(UInt64(7)) { $0 &* 31 &+ UInt64($1.value) }
        var state = seed
        func rnd() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 33) / Double(1 << 31)
        }
        let count = 90 + Int(seed % 120)
        let centers = (0..<10).map { _ in (at: 1800 + rnd() * 83000, spread: 600 + rnd() * 3600) }
        let total = tools.map(\.weight).reduce(0, +)
        let jobs: [UsageJob] = (0..<count).map { _ in
            let c = centers[Int(rnd() * Double(centers.count))]
            let start = min(now - 60, max(now - 86400 + 60, now - 86400 + c.at + (rnd() + rnd() + rnd() - 1.5) * c.spread))
            var pick = rnd() * total
            let tool = tools.first { t in pick -= t.weight; return pick < 0 } ?? tools[0]
            let dur = tool.dur.lowerBound + pow(rnd(), 2) * (tool.dur.upperBound - tool.dur.lowerBound)
            let q = rnd()
            let wait = q < 0.7 ? rnd() * 2 : q < 0.92 ? 2 + rnd() * 38 : q < 0.98 ? 40 + rnd() * 160 : 300 + rnd() * 600
            let x = rnd()
            let rc = x < 0.065 ? 1 : x < 0.09 ? 130 : x < 0.1 ? 143 : 0
            let avg = tool.cores.lowerBound + rnd() * (tool.cores.upperBound - tool.cores.lowerBound)
            let suffix = tool.cmd.hasPrefix("pnpm") && rnd() < 0.3 ? " --filter " + ["web", "api", "ui"][Int(rnd() * 3)] : ""
            return UsageJob(start: start, end: start + dur, wait: wait, rc: rc, running: false, cmd: tool.cmd + suffix,
                            peakCpu: avg * (1.25 + rnd() * 0.8) * 100, peakRss: (tool.gb.lowerBound + rnd() * (tool.gb.upperBound - tool.gb.lowerBound)) * 1024 * 1024,
                            coreHours: avg * dur / 3600)
        }
        let start = now - 86400
        // this project's average cores per bucket: each job spreads its core-seconds over the buckets it touches
        let cores = jobs.reduce(into: [Double](repeating: 0, count: UsageDetail.buckets)) { acc, j in
            let first = max(0, Int((j.start - start) / 900)), last = min(UsageDetail.buckets - 1, Int((j.end - start) / 900))
            guard first <= last else { return }
            for b in first...last {
                let lo = max(j.start, start + Double(b) * 900), hi = min(j.end, start + Double(b + 1) * 900)
                acc[b] += max(0, hi - lo) * (j.coreHours * 3600 / max(j.end - j.start, 1)) / 900 * 2.5
            }
        }
        // other work on the machine: a slow wave plus this project's own load
        let machine = cores.enumerated().map { i, c in max(c, min(15, c + 0.6 + 1.3 * (1 + sin(Double(i) / 9 + Double(seed % 7))) + 0.5 * (1 + sin(Double(i) * 1.7)))) }
        return .make(project: project, now: now, jobs: jobs, cores: cores, machine: machine, ncpu: 16, minSpan: UsageDetailView.minSpan)
    }
}
