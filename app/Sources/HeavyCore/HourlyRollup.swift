// The machine values of each hour, kept 90 days in `machine_hour`: the raw tables are pruned after 7 days. The table is
// added beside them (the schema version stays, older versions never see it) and is filled outside the sampler's own
// transaction, so a failure here loses nothing else.
// SPDX-License-Identifier: MIT
import Foundation

enum HourlyRollup {
    static let keepSeconds = 90.0 * 86400
    /// seconds between two roll-ups
    static let interval = 60.0

    static let create = """
    CREATE TABLE IF NOT EXISTS machine_hour (
      ts INTEGER PRIMARY KEY, samples INTEGER, cpu_avg REAL, cpu_max REAL, free_avg REAL, free_min INTEGER, running_max INTEGER,
      queued_max INTEGER, pressure_max INTEGER, swap_used_max INTEGER, disk_free_min INTEGER, thermal_max INTEGER, job_cpu_sum REAL)
    """

    static let columns = "ts, samples, cpu_avg, cpu_max, free_avg, free_min, running_max, queued_max, pressure_max, swap_used_max, disk_free_min, thermal_max, job_cpu_sum"

    /// `columns` for each hour of the raw tables in [?1, ?2). `job_cpu_sum` is null for hours older than the job samples.
    static let fromRaw = """
    SELECT h.ts, h.samples, h.cpu_avg, h.cpu_max, h.free_avg, h.free_min, h.running_max, h.queued_max, h.pressure_max,
      h.swap_used_max, h.disk_free_min, h.thermal_max,
      CASE WHEN h.ts + 3600 <= (SELECT MIN(ts) FROM samples) THEN NULL ELSE COALESCE(j.cpu, 0) END
    FROM (
      SELECT CAST(m.ts / 3600 AS INTEGER) * 3600 AS ts, COUNT(*) AS samples, AVG(m.busy) AS cpu_avg, MAX(m.busy) AS cpu_max,
        AVG(m.free) AS free_avg, MIN(m.free) AS free_min, MAX(m.holders) AS running_max, MAX(m.queue) AS queued_max,
        MAX(e.pressure) AS pressure_max, MAX(e.swap_used) AS swap_used_max, MIN(e.disk_free) AS disk_free_min,
        MAX(e.thermal) AS thermal_max
      FROM machine m LEFT JOIN machine_ext e ON e.ts = m.ts WHERE m.ts >= ?1 AND m.ts < ?2 GROUP BY 1) h
    LEFT JOIN (SELECT CAST(ts / 3600 AS INTEGER) * 3600 AS ts, SUM(cpu) AS cpu FROM samples WHERE ts >= ?1 AND ts < ?2 GROUP BY 1) j
      ON j.ts = h.ts
    """

    /// Bring the hours up to date: from the hour before the last one stored, or everything there is the first time.
    /// An hour is never replaced by one made of fewer samples (its raw rows may be partly pruned).
    @discardableResult
    static func run(_ db: DB, now: Double) -> Bool {
        guard db.exec(create) else { return false }
        let last = db.rows("SELECT MAX(ts) FROM machine_hour").first?.first as? Double
        // a clock that was ahead must not stop the roll-up until time catches up
        let since = last.map { floor((min($0, now) - 3600) / 3600) * 3600 } ?? 0
        let updates = columns.split(separator: ",").dropFirst().map { name -> String in
            let column = name.trimmingCharacters(in: .whitespaces)
            return "\(column)=excluded.\(column)"
        }.joined(separator: ", ")
        // `WHERE true` tells the parser that ON CONFLICT is not a join condition
        return db.run("INSERT INTO machine_hour(\(columns)) SELECT * FROM (\(fromRaw)) WHERE true "
                      + "ON CONFLICT(ts) DO UPDATE SET \(updates) WHERE excluded.samples >= machine_hour.samples",
                      [since, now + 3600])
            && db.run("DELETE FROM machine_hour WHERE ts < ?", [now - keepSeconds])
    }
}
