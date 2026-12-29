// A made-up machine with a week of history, for the contract fixtures and the query tests. Every value is fixed.
// SPDX-License-Identifier: MIT
import Foundation
@testable import HeavyCore

final class QueryScenario {
    static let now = 1_797_999_184.0

    static let shop = (id: "00000000-0000-4000-8000-000000000001", name: "Payment flow refactor")
    static let members = (id: "00000000-0000-4000-8000-000000000002", name: "Member area redesign")
    static let reports = (id: "00000000-0000-4000-8000-000000000003", name: "Report export fix")
    static let unnamed = "00000000-0000-4000-8000-000000000004"

    let dir: String
    let db: DB
    var alive: Set<Int> = []
    var values: [String: String]

    init(history: Bool = true) throws {
        dir = NSTemporaryDirectory() + "heavycore-query-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        values = ["HOME": dir, "RULES": dir + "/rules", "MAX": "8", "RESERVE_CORES": "4", "STUCK_SECS": "7200"]
        db = DB(dir + "/stats.db")!
        db.exec(versionOneSchema)
        _ = JobStore.upgrade(db, live: [], project: { $0 })
        if history { try fill() }
    }

    func remove() { try? FileManager.default.removeItem(atPath: dir) }

    var context: QueryContext { context(at: Self.now) }

    func context(at now: Double) -> QueryContext {
        QueryContext(config: HeavyConfig(values: values, ncpu: 18), now: now, version: "0.4.0", memoryTotal: 68_719_476_736,
                     isAlive: { self.alive.contains($0) },
                     coreGroups: Array(repeating: "Performance", count: 12) + Array(repeating: "Super", count: 6))
    }

    func run(_ arguments: String...) -> (output: String, status: Int32) { Query.run(arguments, context) }

    /// The parsed answer of a successful query.
    func answer(_ arguments: [String], file: String = #file) -> [String: Any] {
        let result = Query.run(arguments, context)
        let object = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any] ?? [:]
        precondition(result.status == 0, "\(arguments): \(result.output)")
        return object
    }

    /// A job as the sampler and the log import leave it. `run` nil: still running (or never ended when `dead`).
    func job(_ pid: Int, ago: Double, run: Int?, wait: Int = 0, rc: Int? = 0, project: String, cmd: String,
             session: String? = nil, name: String? = nil, cores: Double = 2, mb: Int = 512, sampled: Bool = true) {
        let started = Double(Int(Self.now - ago))
        let key = "\(pid)-\(Int(started))"
        let seconds = run ?? Int(Self.now - started)
        let n = sampled ? seconds / 5 : 0
        let cwd = "/Users/demo/code/" + project
        db.run("""
        INSERT INTO tasks(key, pid, started, ended, cwd, project, cmd, samples, peak_cpu, sum_cpu, peak_rss, last_ts, queued_at, run, rc,
          session_id, session_name) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """, [key, pid, started, run.map { started + Double($0) }, cwd, project, cmd, n, n > 0 ? cores * 100 * 1.5 : 0,
              cores * 100 * Double(n), n > 0 ? mb * 1024 : 0, n > 0 ? started + Double(n * 5) : nil, started - Double(wait), run, rc,
              session, name])
        // samples are only kept for a week
        guard n > 0, ago < 7 * 86400 else { return }
        for i in 1...n {
            db.run("INSERT INTO samples VALUES (?,?,?,?)", [key, started + Double(i * 5), cores * 100, mb * 1024])
        }
    }

    func holder(_ pid: Int, ago: Double, project: String, cmd: String, session: (id: String, name: String)?, wait: Int,
                recorded: Bool = true, awake: Int = 0) throws {
        let since = Double(Int(Self.now - ago))
        let path = dir + "/holders/h-\(pid)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        if recorded {
            try "\(session?.id ?? "")\n\(session?.name ?? "")\n\(Int(since) - wait)\n".write(toFile: path + "/session", atomically: true, encoding: .utf8)
        }
        try "/Users/demo/code/\(project) :: \(cmd)\n".write(toFile: path + "/cmd", atomically: true, encoding: .utf8)
        try "\(pid)\n".write(toFile: path + "/pid", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: since)], ofItemAtPath: path)
        try FileManager.default.createDirectory(atPath: dir + "/awake", withIntermediateDirectories: true)
        try "\(Int(Self.now)) \(awake)\n".write(toFile: dir + "/awake/\(pid)-\(Int(since))", atomically: true, encoding: .utf8)
        alive.insert(pid)
    }

    func ticket(_ pid: Int, ago: Int, lines: String) throws {
        try FileManager.default.createDirectory(atPath: dir + "/queue", withIntermediateDirectories: true)
        let name = "\(Int(Self.now) - ago)-" + String(format: "%07d", pid)
        try ("v2 Mon Jan  1 00:00:00 2026\n" + lines).write(toFile: dir + "/queue/" + name, atomically: true, encoding: .utf8)
        alive.insert(pid)
    }

    /// The heartbeat and snapshot of a heavyd that sampled just now.
    func publish(wip: [Task], queue: [Waiting]) throws {
        let snapshot = Snapshot(now: Self.now - 0.6, ncpu: 18, busy: 6.7, free: 70, limit: 14, cap: 8, min_free: 25, level: "queued",
                                title: "Queued", detail: "", memHog: nil, warn: false, oldest_wait: 700, warm_cores: 0, warm_secs: 10,
                                warm_per_job: 2, machine: [], stats: Stats(starts: 0, fails: 0, wait_median: nil, wait_max: nil),
                                wip: wip, queue: queue, usage: [], pressure: 1, swapUsed: 3_435_973_837, swapTotal: 4_294_967_296,
                                diskFree: 307_000_000_000, thermal: 0,
                                coresBusy: (0..<18).map { Double($0 % 6) / 5 })
        try DaemonLink.publish(state: dir, snapshot: snapshot, pid: getpid(), version: "0.4.0")
    }

    private func fill() throws {
        let shop = Self.shop, members = Self.members, reports = Self.reports
        db.exec("BEGIN")
        // the last day
        job(5001, ago: 82_000, run: 1_800, project: "sample-shop", cmd: "pnpm test", session: shop.id, name: shop.name, cores: 6)
        job(5002, ago: 61_000, run: 3_600, wait: 40, project: "sample-app", cmd: "swift build -c release", session: members.id, name: members.name, cores: 8, mb: 3_072)
        job(5003, ago: 40_000, run: 420, rc: 1, project: "sample-admin", cmd: "pnpm lint", session: reports.id, name: reports.name)
        job(5004, ago: 30_000, run: 95, rc: 130, project: "sample-shop", cmd: "bash -c cd web && npx playwright test", session: shop.id, name: "Payment flow", cores: 3)
        job(5005, ago: 20_000, run: 240, project: "sample-shop", cmd: "cargo build", session: Self.unnamed, name: nil, cores: 4)
        job(5006, ago: 9_000, run: 2, project: "sample-app", cmd: "true", session: "", sampled: false)
        job(5007, ago: 7_000, run: 130, project: "sample-admin (export)", cmd: "GITHUB_TOKEN=••• pnpm install", session: "", cores: 1.5)
        job(5008, ago: 3_500, run: 61, rc: nil, project: "sample-app", cmd: "make test", session: members.id, name: members.name)
        job(5009, ago: 1_800, run: 300, project: "sample-shop", cmd: "pnpm build", session: shop.id, name: shop.name, cores: 5, mb: 2_048)
        job(5010, ago: 900, run: 45, project: "sample-admin", cmd: "pnpm typecheck", session: reports.id, name: reports.name)
        // earlier in the week, and before it
        for day in 2...6 {
            job(5100 + day, ago: Double(day) * 86_400, run: 900, project: "sample-shop", cmd: "pnpm test", session: shop.id, name: shop.name, cores: 6)
            job(5200 + day, ago: Double(day) * 86_400 - 4_000, run: 600, project: "sample-app", cmd: "xcodebuild test", cores: 7)
        }
        job(5300, ago: 9 * 86_400, run: 500, project: "sample-admin", cmd: "pnpm e2e", cores: 2)
        for (pid, project, cmd) in [(5401, "sample-api", "go test ./..."), (5402, "sample-docs", "npm run build"),
                                    (5403, "sample-cli", "make"), (5404, "sample-worker", "pytest")] {
            job(pid, ago: 50_000, run: 200, project: project, cmd: cmd, session: "", cores: 1)
        }
        // the machine: a sample every 30 s for a day, every 5 minutes before that; asleep for two hours
        func machine(_ ts: Double, _ busy: Double, _ free: Int, _ running: Int, _ queued: Int) {
            db.run("INSERT OR REPLACE INTO machine VALUES (?,?,?,?,?)", [ts, busy, free, running, queued])
            db.run("INSERT OR REPLACE INTO machine_ext(ts, pressure, swap_used, swap_total, disk_free, thermal) VALUES (?,?,?,?,?,?)",
                   [ts, free < 25 ? 2 : 1, 3_435_973_837, 4_294_967_296, 307_000_000_000, 0])
        }
        var ts = Self.now - 7 * 86_400
        while ts <= Self.now {
            let ago = Self.now - ts
            let asleep = ago > 43_200 && ago < 50_400 && ago < 86_400
            if !asleep {
                let full = ago > 58_000 && ago < 61_000
                let low = ago > 20_000 && ago < 22_000
                machine(ts, full ? 18 : Double(Int(ago / 600) % 7) + 2, low ? 18 : 70, full ? 6 : 1, full ? 3 : 0)
            }
            ts += ago > 86_400 ? 300 : 30
        }
        db.exec("COMMIT")

        // running: a named session, another one, and a job an older heavy started
        try holder(4101, ago: 184, project: "sample-shop", cmd: "swift build -c release", session: shop, wait: 12)
        try holder(4102, ago: 900, project: "sample-app", cmd: "pnpm test", session: members, wait: 0)
        try holder(4103, ago: 3, project: "sample-admin", cmd: "make lint", session: nil, wait: 0, recorded: false)
        job(4101, ago: 184, run: nil, wait: 12, rc: nil, project: "sample-shop", cmd: "swift build -c release", session: shop.id, name: shop.name, cores: 4.9, mb: 2_048)
        job(4102, ago: 900, run: nil, rc: nil, project: "sample-app", cmd: "pnpm test", session: members.id, name: members.name, cores: 2.5)
        try ticket(4201, ago: 700, lines: "session=\(reports.id)\nsession_name=Report%20export%20fix\ncwd=/Users/demo/code/sample-admin\ncmd=pnpm test --filter export\n")
        try ticket(4202, ago: 60, lines: "session=\nsession_name=\ncwd=/Users/demo/code/sample-shop\ncmd=curl https://user:pw@example.com/x\n")
        try ticket(4203, ago: 5, lines: "")

        func task(_ pid: Int, ago: Double, project: String, cpu: Double, mb: Double) -> Task {
            let since = Double(Int(Self.now - ago))
            return Task(key: "\(pid)-\(Int(since))", pid: pid, project: project, cmd: "", cwd: "/Users/demo/code/" + project,
                        since: since, cpu: cpu, rss: mb * 1024, samples: [])
        }
        try publish(wip: [task(4101, ago: 184, project: "sample-shop", cpu: 520, mb: 2_048),
                          task(4102, ago: 900, project: "sample-app", cpu: 250, mb: 1_024),
                          task(4103, ago: 3, project: "sample-admin", cpu: 90, mb: 100)],
                    queue: [Waiting(pid: 4203, project: "sample-app", cmd: "make", cwd: "/Users/demo/code/sample-app", since: Self.now - 5)])
    }
}
