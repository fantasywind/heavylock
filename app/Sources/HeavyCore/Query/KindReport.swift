// The part of `heavy stats` about kinds: totals by kind and project, and for each lane the stretches of work, so
// a timeline can colour them without listing every job.
// SPDX-License-Identifier: MIT
import Foundation

struct KindReport {
    /// How long one slot of the lanes' segments is, per range: coarser than the series, so the answer stays small.
    static let slots = ["1h": 30, "24h": 600, "7d": 3600, "30d": 14400]
    /// a stretch of several jobs is cut after this many slots, so a busy lane does not become one block
    static let maxMergedSlots = 6
    static let cardsPerSegment = 2
    static let cardCommandLimit = 80
    static let cardReadLimit = 240
    static let maxProjects = 20

    private struct Item {
        let row: TaskRow
        let kind: JobKind
        let end: Double
        let coreSeconds: Double
        let failed: Bool
    }

    private struct Total {
        var jobs = 0
        var runSeconds = 0.0
        var coreSeconds = 0.0
        var failed = 0

        var fields: [String: JSON] {
            ["jobs": .int(jobs), "run_seconds": .int(Query.whole(runSeconds.rounded())),
             "core_hours": .of(coreSeconds / 3600, places: 4), "failed": .int(failed)]
        }
    }

    /// how much of one job falls into a stretch
    private struct Share {
        var coreSeconds = 0.0
        var seconds = 0.0
    }

    private struct Stretch {
        var first: Int
        var last: Int
        var shares: [Int: Share]
        var kind: JobKind
    }

    let from: Double
    let to: Double
    let slot: Int
    private let stopped: Set<String>
    private let live: Set<String>
    private var items: [Item] = []
    private var lanes: [StatsQuery.GroupKey: [Int]] = [:]
    private var byKind: [JobKind: Total] = [:]
    private var byProject: [String: [JobKind: Total]] = [:]

    init(from: Double, to: Double, slot: Int, stopped: Set<String>, live: Set<String>) {
        self.from = from; self.to = to; self.slot = slot
        self.stopped = stopped; self.live = live
    }

    mutating func add(_ row: TaskRow, lane: StatsQuery.GroupKey, project: String, end: Double, coreSeconds: Double, kind: JobKind) {
        let failed = !live.contains(row.key) && !stopped.contains(row.key) && row.rc.map { $0 != 0 && $0 != 130 && $0 != 143 } == true
        lanes[lane, default: []].append(items.count)
        items.append(Item(row: row, kind: kind, end: end, coreSeconds: coreSeconds, failed: failed))
        let run = max(min(end, to) - max(row.started, from), 0)
        func count(_ total: inout Total) {
            total.jobs += 1
            total.runSeconds += run
            total.coreSeconds += coreSeconds
            if failed { total.failed += 1 }
        }
        count(&byKind[kind, default: Total()])
        count(&byProject[project, default: [:]][kind, default: Total()])
    }

    private static func ranked(_ totals: [JobKind: Total]) -> [(key: JobKind, value: Total)] {
        totals.sorted { a, b in
            if a.value.coreSeconds != b.value.coreSeconds { return a.value.coreSeconds > b.value.coreSeconds }
            if a.value.jobs != b.value.jobs { return a.value.jobs > b.value.jobs }
            return a.key.rawValue < b.key.rawValue
        }
    }

    private static func json(_ totals: [JobKind: Total]) -> JSON {
        .array(ranked(totals).map { kind, total in .object(total.fields.merging(["kind": .string(kind.rawValue)]) { a, _ in a }) })
    }

    func totals() -> JSON { Self.json(byKind) }

    /// The busiest projects; the rest and the jobs without one share an entry whose name is null.
    func projectTotals() -> JSON {
        func sum(_ kinds: [JobKind: Total]) -> Total {
            kinds.values.reduce(into: Total()) { out, t in
                out.jobs += t.jobs; out.runSeconds += t.runSeconds; out.coreSeconds += t.coreSeconds; out.failed += t.failed
            }
        }
        let named = byProject.filter { !$0.key.isEmpty }.map { (name: $0.key, kinds: $0.value, total: sum($0.value)) }
            .sorted { a, b in
                if a.total.coreSeconds != b.total.coreSeconds { return a.total.coreSeconds > b.total.coreSeconds }
                if a.total.jobs != b.total.jobs { return a.total.jobs > b.total.jobs }
                return a.name < b.name
            }
        var rest = byProject[""] ?? [:]
        for entry in named.dropFirst(Self.maxProjects) {
            rest.merge(entry.kinds) { a, b in
                Total(jobs: a.jobs + b.jobs, runSeconds: a.runSeconds + b.runSeconds, coreSeconds: a.coreSeconds + b.coreSeconds,
                      failed: a.failed + b.failed)
            }
        }
        func entry(_ name: String?, _ kinds: [JobKind: Total], _ total: Total) -> JSON {
            .object(total.fields.merging(["name": .of(name), "kinds": Self.json(kinds)]) { a, _ in a })
        }
        var out = named.prefix(Self.maxProjects).map { entry($0.name, $0.kinds, $0.total) }
        if !rest.isEmpty { out.append(entry(nil, rest, sum(rest))) }
        return .array(out)
    }

    // MARK: Segments

    /// The shown lanes in order, everything else together, and the jobs the segments name.
    func segments(shown: [StatsQuery.GroupKey]) -> (lanes: [JSON], other: JSON, referenced: [TaskRow]) {
        var named = Set<Int>()
        let each = shown.map { segments(lanes[$0] ?? [], &named) }
        let keys = Set(shown)
        let rest = segments(lanes.filter { !keys.contains($0.key) }.flatMap(\.value).sorted(), &named)
        return (each, rest, named.sorted().map { items[$0].row })
    }

    private func dominant(_ shares: [Int: Share]) -> JobKind {
        var sums = Array(repeating: Share(), count: JobKind.allCases.count)
        var present = Array(repeating: false, count: JobKind.allCases.count)
        for (i, share) in shares {
            let kind = JobKind.allCases.firstIndex(of: items[i].kind) ?? 0
            sums[kind].coreSeconds += share.coreSeconds
            sums[kind].seconds += share.seconds
            present[kind] = true
        }
        var best: Int?
        for k in sums.indices where present[k] {
            if let b = best, (sums[b].coreSeconds, sums[b].seconds) >= (sums[k].coreSeconds, sums[k].seconds) { continue }
            best = k
        }
        return JobKind.allCases[best ?? 0]
    }

    private func segments(_ members: [Int], _ named: inout Set<Int>) -> JSON {
        let width = Double(slot)
        let count = max(Int(((to - from) / width).rounded(.up)), 1)
        func index(_ ts: Double) -> Int { min(max(Query.whole(floor((ts - from) / width)), 0), count - 1) }
        var slots: [Int: [Int: Share]] = [:]
        for i in members {
            let item = items[i]
            let started = item.row.started
            let length = max(item.end - started, 1)
            // a job that ends on a boundary does not reach into the next slot
            for s in index(started)...index(max(started, item.end - 0.001)) {
                let start = from + Double(s) * width
                let overlap = max(min(item.end, start + width) - max(started, start), 0)
                slots[s, default: [:]][i] = Share(coreSeconds: item.coreSeconds * overlap / length, seconds: overlap)
            }
        }

        var stretches: [Stretch] = []
        for s in slots.keys.sorted() {
            guard let shares = slots[s] else { continue }
            let kind = dominant(shares)
            if var last = stretches.last, last.last == s - 1, last.kind == kind,
               (shares.count == 1 && last.shares.count == 1 && last.shares.keys.first == shares.keys.first)
                || s - last.first < Self.maxMergedSlots {
                last.last = s
                last.shares.merge(shares) { Share(coreSeconds: $0.coreSeconds + $1.coreSeconds, seconds: $0.seconds + $1.seconds) }
                stretches[stretches.count - 1] = last
            } else {
                stretches.append(Stretch(first: s, last: s, shares: shares, kind: kind))
            }
        }

        return .array(stretches.map { stretch in
            var jobs: [JobKind: (jobs: Int, coreSeconds: Double, seconds: Double)] = [:]
            var start = Double.greatestFiniteMagnitude, end = 0.0, core = 0.0, failed = 0
            for (i, share) in stretch.shares {
                let item = items[i]
                var kind = jobs[item.kind] ?? (0, 0, 0)
                kind = (kind.jobs + 1, kind.coreSeconds + share.coreSeconds, kind.seconds + share.seconds)
                jobs[item.kind] = kind
                start = min(start, item.row.started)
                end = max(end, item.end)
                core += share.coreSeconds
                if item.failed { failed += 1 }
            }
            let top = stretch.shares.sorted { a, b in
                if a.value.coreSeconds != b.value.coreSeconds { return a.value.coreSeconds > b.value.coreSeconds }
                if a.value.seconds != b.value.seconds { return a.value.seconds > b.value.seconds }
                return a.key < b.key
            }.prefix(Self.cardsPerSegment).map(\.key)
            named.formUnion(top)
            let lower = max(from + Double(stretch.first) * width, start)
            let upper = min(from + Double(stretch.last + 1) * width, end)
            let composition = jobs.sorted { a, b in
                if a.value.coreSeconds != b.value.coreSeconds { return a.value.coreSeconds > b.value.coreSeconds }
                if a.value.seconds != b.value.seconds { return a.value.seconds > b.value.seconds }
                return a.key.rawValue < b.key.rawValue
            }
            return .object([
                "from": .of(lower), "to": .of(max(upper, lower)),
                "kind": .string(stretch.kind.rawValue),
                "jobs": .int(stretch.shares.count),
                "failed": .int(failed),
                "core_hours": .of(core / 3600, places: 4),
                "kinds": .array(composition.map { kind, v in
                    .object(["kind": .string(kind.rawValue), "jobs": .int(v.jobs), "core_hours": .of(v.coreSeconds / 3600, places: 4)])
                }),
                "keys": .array(top.map { .string(items[$0].row.key) }),
            ])
        })
    }

    // MARK: Cards

    /// What a hover card shows of a job: the fields of the same names in a job object, the command shortened.
    static func card(_ row: TaskRow, running: Bool, stopped: Bool, kind: JobKind, sample: Task?, now: Double) -> JSON {
        let run = running ? Query.whole(max(now - row.started, 0))
            : row.run ?? row.ended.map { Query.whole(max($0 - row.started, 0)) }
        let measured = (run ?? 5) >= 5 && row.samples > 0
        // a command can be a whole program: the card shows its start, redacted as a text that was cut
        var start = String(row.cmd.prefix(cardReadLimit))
        let shortened = start.utf8.count < row.cmd.utf8.count
        // an address cut before its `@` or `/`: what is left may be a token
        if shortened, let scheme = start.range(of: "://", options: .backwards),
           !start[scheme.upperBound...].contains(where: { "/@\"'".contains($0) || $0.isWhitespace }) {
            start = start[..<scheme.upperBound] + Redactor.mark
        }
        let cut = shortened || !running && row.samples == 0 && row.cmd.utf8.count >= Job.logCut
        let safe = row.cmd.isEmpty ? nil : Redactor.redact(start.replacingOccurrences(of: "\n", with: " "), cut: cut)
        let result: String? = running ? nil : stopped ? "stopped" : Job.result(row.rc)
        let project = row.project.isEmpty ? nil : ProjectLabel.split(row.project)
        let fields: [String: JSON] = [
            "key": .string(row.key),
            "kind": .string(kind.rawValue),
            "command_label": .of(safe.map { CommandLabel.make(String($0.text.prefix(Job.logCut))) }),
            "command": .of(safe.map { String($0.text.prefix(cardCommandLimit)) }),
            "command_redacted": .bool(safe.map { $0.redacted || $0.text.contains(Redactor.mark) } ?? false),
            "project": .of(Redactor.shown(project?.project)),
            "worktree": .of(Redactor.shown(project?.worktree)),
            "state": .string(running ? "running" : "ended"),
            "result": .of(result),
            "started_at": .of(row.started),
            "ended_at": .of(running ? nil : row.ended),
            "run_seconds": .of(run),
            "cpu_cores_avg": .of(measured ? row.sumCpu / Double(row.samples) / 100 : nil, places: 2),
            "memory_bytes_peak": .of(measured ? Query.whole(max(row.peakRss, sample?.rss ?? 0) * 1024) : nil),
        ]
        return .object(fields)
    }
}
