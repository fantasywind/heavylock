// Synthetic data for screenshots and CI snapshot tests (no real projects or paths).
// SPDX-License-Identifier: MIT
import Foundation

enum Demo {
    static func snapshot(now: Double = Date().timeIntervalSince1970, queued: Bool = false) -> Snapshot {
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
                        detail: queued ? L("CPU busy") : LF("%.1f cores free", 12 - busy),
                        warn: queued, oldest_wait: queued ? 42 : 0, warm_cores: 0, warm_secs: 10, warm_per_job: 2,
                        machine: machine, stats: Stats(starts: 46, fails: 2, wait_median: 2, wait_max: 41),
                        wip: wip, queue: queue, usage: usage)
    }
}
