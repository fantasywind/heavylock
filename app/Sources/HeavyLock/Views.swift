// Menu bar icon, panel sections and the per-job detail panel, drawn with AppKit.
// SPDX-License-Identifier: MIT
import HeavyCore
import AppKit

enum Style {
    static let panelWidth: CGFloat = 440
    static let detailWidth: CGFloat = 460
    static let pad: CGFloat = 14
    static let cpu = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1)
    static let mem = NSColor(srgbRed: 175 / 255, green: 82 / 255, blue: 222 / 255, alpha: 1)
    static let queue = NSColor(srgbRed: 1, green: 159 / 255, blue: 10 / 255, alpha: 1)
    static let limit = NSColor.systemRed.withAlphaComponent(0.75)

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedDigitSystemFont(ofSize: size, weight: weight) }
}

/// Draw one line of text in a flipped view; truncated with an ellipsis beyond maxW.
@discardableResult
func drawText(_ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat,
              align: NSTextAlignment = .left, maxW: CGFloat = .greatestFiniteMagnitude) -> CGFloat {
    let para = NSMutableParagraphStyle()
    para.lineBreakMode = .byTruncatingTail
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: para]
    let size = (s as NSString).size(withAttributes: attrs)
    let w = min(size.width, maxW)
    let ox = align == .right ? x - w : x
    (s as NSString).draw(with: NSRect(x: ox, y: y, width: w + 1, height: size.height),
                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
    return w
}

// MARK: - Charts

struct ChartSpec {
    var points: [(Double, Double)]
    var t0: Double
    var t1: Double
    var ymax: Double
    var color: NSColor
    var limit: Double? = nil
    var limitLabel: String? = nil
    var yLabel: (Double) -> String = { "\(Int($0.rounded()))" }
    var axes = true
}

func drawChart(_ c: ChartSpec, in rect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    let axisW: CGFloat = c.axes ? 44 : 0
    let timeH: CGFloat = c.axes ? 14 : 0
    let plot = NSRect(x: rect.minX, y: rect.minY, width: rect.width - axisW, height: rect.height - timeH)

    for frac in [0.0, 0.5, 1.0] {
        let y = plot.maxY - CGFloat(frac) * plot.height
        ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(frac == 0 ? 0.22 : 0.09).cgColor)
        ctx.setLineWidth(frac == 0 ? 1 : 0.5)
        ctx.move(to: CGPoint(x: plot.minX, y: y)); ctx.addLine(to: CGPoint(x: plot.maxX, y: y)); ctx.strokePath()
        if c.axes {
            let ly = frac == 1 ? y : (frac == 0 ? y - 13 : y - 7)
            drawText(c.yLabel(c.ymax * frac), Style.mono(10), .tertiaryLabelColor, x: rect.maxX, y: ly, align: .right)
        }
    }

    let span = max(c.t1 - c.t0, 1)
    let pts = c.points.filter { $0.0 >= c.t0 && $0.0 <= c.t1 }.map { p in
        CGPoint(x: plot.minX + CGFloat((p.0 - c.t0) / span) * plot.width,
                y: plot.maxY - CGFloat(min(max(p.1 / max(c.ymax, 1e-9), 0), 1)) * plot.height)
    }
    if let first = pts.first, let last = pts.last {
        let line = CGMutablePath()
        line.move(to: first)
        pts.dropFirst().forEach { line.addLine(to: $0) }
        if pts.count == 1 { line.addLine(to: CGPoint(x: first.x + 1, y: first.y)) }
        let area = CGMutablePath()
        area.addPath(line)
        area.addLine(to: CGPoint(x: last.x, y: plot.maxY))
        area.addLine(to: CGPoint(x: first.x, y: plot.maxY))
        area.closeSubpath()
        ctx.saveGState()
        ctx.addPath(area); ctx.clip()
        let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [c.color.withAlphaComponent(0.40).cgColor, c.color.withAlphaComponent(0.04).cgColor] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: plot.minY), end: CGPoint(x: 0, y: plot.maxY), options: [])
        ctx.restoreGState()
        ctx.addPath(line)
        ctx.setStrokeColor(c.color.cgColor)
        ctx.setLineWidth(c.axes ? 1.5 : 1.2); ctx.setLineJoin(.round); ctx.setLineCap(.round)
        ctx.strokePath()
    }

    if let lim = c.limit, lim > 0, lim < c.ymax {
        let y = plot.maxY - CGFloat(lim / c.ymax) * plot.height
        ctx.setStrokeColor(Style.limit.cgColor)
        ctx.setLineWidth(1); ctx.setLineDash(phase: 0, lengths: [4, 3])
        ctx.move(to: CGPoint(x: plot.minX, y: y)); ctx.addLine(to: CGPoint(x: plot.maxX, y: y)); ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        if c.axes, let label = c.limitLabel {
            drawText(label, Style.font(10, .medium), Style.limit, x: plot.minX + 2, y: y - 14)
        }
    }

    if c.axes {
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        drawText(f.string(from: Date(timeIntervalSince1970: c.t0)), Style.mono(10), .tertiaryLabelColor, x: plot.minX, y: plot.maxY + 2)
        drawText(L("now"), Style.font(10), .tertiaryLabelColor, x: plot.maxX, y: plot.maxY + 2, align: .right)
    }
}

class FlippedView: NSView { override var isFlipped: Bool { true } }

// MARK: - Panel sections

/// Machine summary: status line, three 30-minute charts, last-hour stats
final class SummaryView: FlippedView {
    let snap: Snapshot
    init(_ snap: Snapshot) {
        self.snap = snap
        super.init(frame: .zero)
        frame.size = NSSize(width: Style.panelWidth, height: Self.height(snap))
        if let hog = snap.memHog {
            // hover the status line or the memory chart for the culprit
            let tip = LF("Largest memory user: %@", hog) as NSString
            addToolTip(NSRect(x: 0, y: 0, width: Style.panelWidth, height: Style.pad + 26), owner: tip, userData: nil)
            addToolTip(NSRect(x: 0, y: Style.pad + 26 + 36, width: Style.panelWidth, height: 36), owner: tip, userData: nil)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    static func height(_ s: Snapshot) -> CGFloat { Style.pad + 26 + 3 * 36 + 8 + 1 + 10 + 30 + 6 }

    override func draw(_ dirty: NSRect) {
        let W = bounds.width, P = Style.pad
        var y = P
        // the status line always takes one row so nothing below moves
        let tone: NSColor = {
            switch snap.level {
            case "ok": return .systemGreen
            case "pending": return .secondaryLabelColor
            case "late": return .systemRed
            default: return .systemOrange
            }
        }()
        tone.setFill()
        NSBezierPath(ovalIn: NSRect(x: P, y: y + 5, width: 7, height: 7)).fill()
        let tw = drawText(snap.title, Style.font(12, .semibold), .labelColor, x: P + 13, y: y)
        drawText(snap.detail, Style.font(12), .secondaryLabelColor, x: P + 13 + tw + 8, y: y, maxW: W - P * 2 - tw - 21)
        y += 26
        let rows = snap.machineRows
        let t0 = snap.now - 1800
        let peakQ = rows.map(\.queue).max() ?? 0
        let lines: [(String, String, ChartSpec)] = [
            ("CPU", snap.busy < 0 ? "—" : LF("%.1f / %d cores", snap.busy, snap.ncpu),   // negative: no sample yet
             ChartSpec(points: rows.filter { $0.busy >= 0 }.map { ($0.ts, $0.busy) }, t0: t0, t1: snap.now, ymax: Double(snap.ncpu),
                       color: Style.cpu, limit: Double(snap.limit), axes: false)),
            (L("Memory"), snap.free < 0 ? "—" : LF("%.0f%% free", snap.free),   // negative: the source does not report memory
             ChartSpec(points: rows.filter { $0.free >= 0 }.map { ($0.ts, $0.free) }, t0: t0, t1: snap.now, ymax: 100,
                       color: Style.mem, limit: Double(snap.min_free), axes: false)),
            (L("Queue"), "\(snap.queue.count)",
             ChartSpec(points: rows.filter { $0.queue >= 0 }.map { ($0.ts, $0.queue) }, t0: t0, t1: snap.now, ymax: niceMax(peakQ, 5),
                       color: Style.queue, axes: false)),
        ]
        for (label, value, chart) in lines {
            drawText(label, Style.font(11, .semibold), .secondaryLabelColor, x: P, y: y + 1)
            drawText(value, Style.mono(13, .semibold), .labelColor, x: P, y: y + 14)
            drawChart(chart, in: NSRect(x: P + 120, y: y + 2, width: W - P * 2 - 120, height: 28))
            y += 36
        }
        y += 8
        NSColor.separatorColor.setFill()
        NSRect(x: P, y: y, width: W - P * 2, height: 1).fill()
        y += 10
        let st = snap.stats
        let cells: [(String, String)] = [
            (L("Running"), "\(snap.wip.count)"),
            (L("Started (1h)"), st.starts < 0 ? "—" : "\(st.starts)"),
            (L("Median wait"), st.wait_median.map(fmtDur) ?? "—"),
            (L("Longest wait"), st.wait_max.map(fmtDur) ?? "—"),
            (L("Failed"), st.fails < 0 ? "—" : "\(st.fails)"),
        ]
        let colW = (W - P * 2) / CGFloat(cells.count)
        for (i, (k, v)) in cells.enumerated() {
            let x = P + CGFloat(i) * colW
            drawText(k, Style.font(10), .tertiaryLabelColor, x: x, y: y, maxW: colW - 4)
            drawText(v, Style.mono(12, .medium), .labelColor, x: x, y: y + 13, maxW: colW - 4)
        }
    }
}

/// Section header (not interactive)
final class HeaderView: FlippedView {
    let title: String
    init(_ title: String) {
        self.title = title
        super.init(frame: NSRect(x: 0, y: 0, width: Style.panelWidth, height: 24))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirty: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: Style.pad, y: 0, width: bounds.width - Style.pad * 2, height: 1).fill()
        drawText(title, Style.font(10, .semibold), .tertiaryLabelColor, x: Style.pad, y: 8)
    }
}

/// One line above the footer: heavyd is missing or could not be verified (the app then runs on its own)
final class HintView: FlippedView {
    let text: String
    init(_ text: String) {
        self.text = text
        super.init(frame: NSRect(x: 0, y: 0, width: Style.panelWidth, height: 26))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirty: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: Style.pad, y: 0, width: bounds.width - Style.pad * 2, height: 1).fill()
        drawText(text, Style.font(11), .secondaryLabelColor, x: Style.pad, y: 7, maxW: bounds.width - Style.pad * 2)
    }
}

/// One job row: sparkline, project and command, right-aligned numbers
final class RowView: FlippedView {
    enum Kind { case running(Task), waiting(Waiting), empty(blocked: Bool) }
    let kind: Kind
    let now: Double
    var hovered = false { didSet { needsDisplay = true } }
    var onHover: ((RowView, Bool) -> Void)?
    var onClick: (() -> Void)?

    init(_ kind: Kind, now: Double) {
        self.kind = kind
        self.now = now
        super.init(frame: NSRect(x: 0, y: 0, width: Style.panelWidth, height: 28))
    }
    required init?(coder: NSCoder) { fatalError() }

    var interactive: Bool { if case .empty = kind { return false } else { return true } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        if interactive {
            addTrackingArea(NSTrackingArea(rect: bounds, options: hovered ? [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .assumeInside] : [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
    }
    override func mouseEntered(with e: NSEvent) { hovered = true; onHover?(self, true) }
    override func mouseExited(with e: NSEvent) { hovered = false; onHover?(self, false) }
    override func mouseUp(with e: NSEvent) { onClick?() }

    override func draw(_ dirty: NSRect) {
        let P = Style.pad, W = bounds.width
        if hovered {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        // right-hand columns, right to left: memory, CPU, elapsed
        let colMem: CGFloat = 62, colCpu: CGFloat = 46, colTime: CGFloat = 58
        let xMem = W - P, xCpu = xMem - colMem, xTime = xCpu - colCpu
        let textY: CGFloat = 7
        let nameX = P + 40
        let nameMaxRight = xTime - colTime - 8
        switch kind {
        case .empty(let blocked):
            // empty slot: dot = would start now, dash = held back by CPU / memory (same as the menu bar icon)
            NSColor.tertiaryLabelColor.setFill()
            if blocked { NSRect(x: P + 12, y: 13.5, width: 8, height: 1.5).fill() }
            else { NSBezierPath(ovalIn: NSRect(x: P + 14, y: 12, width: 4, height: 4)).fill() }
        case .running(let t):
            let recent = t.samples.filter { $0[0] >= now - 300 }.map { ($0[0], $0[1]) }
            drawChart(ChartSpec(points: recent, t0: now - 300, t1: now, ymax: niceMax(recent.map(\.1).max() ?? 100, 100),
                                color: Style.cpu, axes: false),
                      in: NSRect(x: P, y: 6, width: 32, height: 16))
            drawNameCmd(t.project, t.cmd, x: nameX, y: textY, maxRight: nameMaxRight, dim: false)
            drawText(t.since < 0 ? "—" : fmtDur(now - t.since), Style.mono(11), .secondaryLabelColor, x: xTime, y: textY, align: .right)
            drawText(t.cpu < 0 ? "—" : String(format: "%.0f%%", t.cpu), Style.mono(11, .medium), .labelColor, x: xCpu, y: textY, align: .right)
            drawText(t.rss < 0 ? "—" : fmtMem(t.rss), Style.mono(11), .secondaryLabelColor, x: xMem, y: textY, align: .right)
        case .waiting(let w):
            let wait = w.since < 0 ? 0 : now - w.since   // negative since: the source has no start time
            // same mark as a queued cell in the menu bar icon
            let mark = NSBezierPath(roundedRect: NSRect(x: P + 11, y: 9, width: 10, height: 10), xRadius: 2, yRadius: 2)
            mark.lineWidth = 1.5
            (wait > 600 ? NSColor.systemRed : NSColor.systemOrange).setStroke()
            mark.stroke()
            drawNameCmd(w.project, w.cmd, x: nameX, y: textY, maxRight: nameMaxRight, dim: false)
            drawText(w.since < 0 ? "—" : LF("waiting %@", fmtDur(wait)), Style.mono(11), wait > 600 ? .systemRed : .secondaryLabelColor, x: xTime, y: textY, align: .right)
        }
    }

    private func drawNameCmd(_ name: String, _ cmd: String, x: CGFloat, y: CGFloat, maxRight: CGFloat, dim: Bool) {
        let avail = maxRight - x
        let nameW = drawText(name, Style.font(12, .medium), dim ? .secondaryLabelColor : .labelColor, x: x, y: y - 1, maxW: min(150, avail * 0.6))
        drawText(cmd, Style.font(11), .tertiaryLabelColor, x: x + nameW + 8, y: y, maxW: max(0, avail - nameW - 8))
    }
}

/// Per-project usage over 24 hours: CPU core-hours bar, runs, average wait, missed
final class UsageView: FlippedView {
    static let rows = 6
    static let rowsTop: CGFloat = 26
    let usage: [Usage?]
    /// Project whose detail is open or pending: its row stays highlighted
    var highlighted: String? { didSet { if highlighted != oldValue { needsDisplay = true } } }
    /// Pointer over a project row (project name and row index) or over an empty row (nil)
    var onHover: ((UsageView, Usage?, Int) -> Void)?
    var onLeave: (() -> Void)?
    init(_ usage: [Usage?], highlighted: String? = nil) {
        self.usage = usage
        self.highlighted = highlighted
        super.init(frame: NSRect(x: 0, y: 0, width: Style.panelWidth, height: Self.rowsTop + CGFloat(Self.rows) * 26 + 6))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    func rowRect(_ i: Int) -> NSRect { NSRect(x: 0, y: Self.rowsTop + CGFloat(i) * 26, width: bounds.width, height: 26) }
    private func report(_ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let i = Int(floor((p.y - Self.rowsTop) / 26))
        guard i >= 0, i < usage.count else { onHover?(self, nil, -1); return }
        onHover?(self, usage[i], i)
    }
    override func mouseEntered(with e: NSEvent) { report(e) }
    override func mouseMoved(with e: NSEvent) { report(e) }
    override func mouseExited(with e: NSEvent) { onLeave?() }

    override func draw(_ dirty: NSRect) {
        let P = Style.pad, W = bounds.width
        NSColor.separatorColor.setFill()
        NSRect(x: P, y: 0, width: W - P * 2, height: 1).fill()
        let colMissed: CGFloat = 46, colWait: CGFloat = 54, colRuns: CGFloat = 42, colCpu: CGFloat = 58
        let xMissed = W - P, xWait = xMissed - colMissed, xRuns = xWait - colWait, xCpu = xRuns - colRuns
        drawText(L("Last 24 hours"), Style.font(10, .semibold), .tertiaryLabelColor, x: P, y: 8)
        for (t, x) in [(L("Core-h"), xCpu), (L("Runs"), xRuns), (L("Avg wait"), xWait), (L("Missed"), xMissed)] {
            drawText(t, Style.font(10), .tertiaryLabelColor, x: x, y: 8, align: .right)
        }
        let maxCore = max(usage.compactMap { $0?.core_hours }.max() ?? 1, 0.0001)
        let barX = P + 140, barW = xCpu - colCpu - barX - 6
        var y: CGFloat = Self.rowsTop
        for slot in usage {
            guard let u = slot else { y += 26; continue }
            if u.project == highlighted {
                NSColor.labelColor.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: NSRect(x: 6, y: y + 1, width: W - 12, height: 24), xRadius: 5, yRadius: 5).fill()
            }
            drawText(u.project, Style.font(12, .medium), .labelColor, x: P, y: y + 4, maxW: 134)
            let frac = CGFloat(u.core_hours / maxCore)
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: NSRect(x: barX, y: y + 9, width: barW, height: 6), xRadius: 3, yRadius: 3).fill()
            Style.cpu.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: NSRect(x: barX, y: y + 9, width: max(2, barW * frac), height: 6), xRadius: 3, yRadius: 3).fill()
            drawText(String(format: u.core_hours >= 10 ? "%.0f" : "%.1f", u.core_hours), Style.mono(11, .medium), .labelColor, x: xCpu, y: y + 5, align: .right)
            drawText("\(u.runs)", Style.mono(11), .secondaryLabelColor, x: xRuns, y: y + 5, align: .right)
            drawText(u.runs > 0 ? fmtDur(u.wait_total / Double(u.runs)) : "—", Style.mono(11), .secondaryLabelColor, x: xWait, y: y + 5, align: .right)
            drawText(u.missed > 0 ? "\(u.missed)" : "—", Style.mono(11), u.missed > 0 ? .systemOrange : .tertiaryLabelColor, x: xMissed, y: y + 5, align: .right)
            y += 26
        }
    }
}

/// Footer actions
final class FooterView: FlippedView {
    var onOpenLogs: (() -> Void)?
    var onSettings: (() -> Void)?
    var onQuit: (() -> Void)?
    init() { super.init(frame: NSRect(x: 0, y: 0, width: Style.panelWidth, height: 34)) ; build() }
    required init?(coder: NSCoder) { fatalError() }
    private func build() {
        let settings = NSButton(title: L("Settings…"), target: self, action: #selector(openSettings))
        let logs = NSButton(title: L("Logs"), target: self, action: #selector(openLogs))
        let quit = NSButton(title: L("Quit"), target: self, action: #selector(quit))
        for b in [settings, logs, quit] {
            b.isBordered = false
            b.font = Style.font(11)
            b.contentTintColor = .secondaryLabelColor
            b.sizeToFit()
            addSubview(b)
        }
        settings.frame.origin = NSPoint(x: Style.pad - 2, y: 9)
        logs.frame.origin = NSPoint(x: settings.frame.maxX + 10, y: 9)
        quit.frame.origin = NSPoint(x: bounds.width - Style.pad - quit.frame.width + 2, y: 9)
    }
    override func draw(_ dirty: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: Style.pad, y: 0, width: bounds.width - Style.pad * 2, height: 1).fill()
    }
    @objc private func openLogs() { onOpenLogs?() }
    @objc private func openSettings() { onSettings?() }
    @objc private func quit() { onQuit?() }
}

// MARK: - Detail panel

final class DetailView: FlippedView {
    let task: Task
    let now: Double
    init(_ task: Task, now: Double) {
        self.task = task
        self.now = now
        let chartBlock: CGFloat = 26 + 104 + 14
        let height: CGFloat = 14 + 18 + 24 + 2 * chartBlock + 1 + 10 + 30 + 10
        super.init(frame: NSRect(x: 0, y: 0, width: Style.detailWidth, height: height))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirty: NSRect) {
        let W = bounds.width, P = Style.pad
        var y = P
        drawText(task.project, Style.font(13, .semibold), .labelColor, x: P, y: y, maxW: W - P * 2 - 80)
        drawText(fmtDur(now - task.since), Style.mono(12), .secondaryLabelColor, x: W - P, y: y + 1, align: .right)
        y += 18
        drawText(task.cmd, Style.font(11), .secondaryLabelColor, x: P, y: y, maxW: W - P * 2)
        y += 24

        let cpus = task.samples.map { $0[1] }
        let mems = task.samples.map { $0[2] }
        let t0 = min(task.since, task.samples.first?[0] ?? task.since)
        let t1 = max(now, t0 + 60)
        let sections: [(String, String, String, ChartSpec)] = [
            ("CPU", String(format: "%.0f%%", task.cpu), LF("peak %.0f%%", cpus.max() ?? task.cpu),
             ChartSpec(points: task.samples.map { ($0[0], $0[1]) }, t0: t0, t1: t1, ymax: niceMax(cpus.max() ?? 100, 50),
                       color: Style.cpu, yLabel: { "\(Int($0.rounded()))%" })),
            (L("Memory"), fmtMem(task.rss), LF("peak %@", fmtMem(mems.max() ?? task.rss)),
             ChartSpec(points: task.samples.map { ($0[0], $0[2]) }, t0: t0, t1: t1, ymax: niceMax(mems.max() ?? 1, 512 * 1024),
                       color: Style.mem, yLabel: { v in v >= 1024 * 1024 ? String(format: "%.1fG", v / 1024 / 1024) : String(format: "%.0fM", v / 1024) })),
        ]
        for (label, value, sub, chart) in sections {
            drawText(label, Style.font(11, .semibold), .secondaryLabelColor, x: P, y: y + 4)
            let vw = drawText(value, Style.mono(16, .semibold), .labelColor, x: W - P, y: y, align: .right)
            drawText(sub, Style.font(11), .tertiaryLabelColor, x: W - P - vw - 10, y: y + 5, align: .right)
            y += 26
            drawChart(chart, in: NSRect(x: P, y: y, width: W - P * 2, height: 104))
            y += 104 + 14
        }
        NSColor.separatorColor.setFill()
        NSRect(x: P, y: y, width: W - P * 2, height: 1).fill()
        y += 10
        let cells: [(String, String)] = [
            (L("Avg CPU"), cpus.isEmpty ? "—" : String(format: "%.0f%%", cpus.reduce(0, +) / Double(cpus.count))),
            (L("Peak CPU"), cpus.max().map { String(format: "%.0f%%", $0) } ?? "—"),
            (L("Peak memory"), mems.max().map(fmtMem) ?? "—"),
            ("pid", "\(task.pid)"),
        ]
        let colW = (W - P * 2) / CGFloat(cells.count)
        for (i, (k, v)) in cells.enumerated() {
            let x = P + CGFloat(i) * colW
            drawText(k, Style.font(10), .tertiaryLabelColor, x: x, y: y)
            drawText(v, Style.mono(12, .medium), .labelColor, x: x, y: y + 13)
        }
    }
}

// MARK: - Panel windows

final class PanelWindow: NSPanel {
    init(width: CGFloat) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        let fx = NSVisualEffectView()
        fx.material = .menu
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 10
        fx.layer?.masksToBounds = true
        contentView = fx
    }
    override var canBecomeKey: Bool { true }
}

/// Stack views top to bottom in one flipped view
func stack(_ views: [NSView], width: CGFloat) -> FlippedView {
    let root = FlippedView()
    var y: CGFloat = 4
    for v in views {
        v.frame.origin = NSPoint(x: 0, y: y)
        v.frame.size.width = width
        root.addSubview(v)
        y += v.frame.height
    }
    root.frame = NSRect(x: 0, y: 0, width: width, height: y + 2)
    return root
}

// MARK: - Menu bar icon

/// Menu bar icon with one cell per allowed concurrent job (fixed width):
/// filled = running, outlined = queued, dot = would start now, dash = held back by CPU / memory
func gridIcon(running: Int, waiting: Int, ready: Int, cap: Int, tint: NSColor?) -> NSImage {
    let cols = max(1, Int((Double(cap) / 2).rounded(.up)))
    let cell: CGFloat = 6.5, gap: CGFloat = 1.5
    let size = NSSize(width: CGFloat(cols) * cell + CGFloat(cols - 1) * gap + 1, height: 16)
    let img = NSImage(size: size, flipped: true) { _ in
        let color = tint ?? .black
        let top = (size.height - (2 * cell + gap)) / 2
        for i in 0..<cap {
            let r = NSRect(x: 0.5 + CGFloat(i % cols) * (cell + gap), y: top + CGFloat(i / cols) * (cell + gap), width: cell, height: cell)
            if i < running {
                color.setFill(); NSBezierPath(roundedRect: r, xRadius: 1.2, yRadius: 1.2).fill()
            } else if i < running + waiting {
                color.setStroke()
                let p = NSBezierPath(roundedRect: r.insetBy(dx: 0.6, dy: 0.6), xRadius: 1, yRadius: 1); p.lineWidth = 1.1; p.stroke()
            } else if i < running + waiting + ready {
                color.withAlphaComponent(0.45).setFill()
                NSBezierPath(ovalIn: NSRect(x: r.midX - 1.2, y: r.midY - 1.2, width: 2.4, height: 2.4)).fill()
            } else {
                color.withAlphaComponent(0.35).setFill()
                NSRect(x: r.minX + 1.2, y: r.midY - 0.6, width: r.width - 2.4, height: 1.2).fill()
            }
        }
        return true
    }
    img.isTemplate = tint == nil
    return img
}

