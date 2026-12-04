// Hover panel for one project in "Last 24 hours": summary, job timeline with tooltip, top commands.
// SPDX-License-Identifier: MIT
import AppKit

final class UsageDetailView: FlippedView {
    static let pad: CGFloat = 16
    static let timelineW: CGFloat = Style.detailWidth - pad * 2
    static let timelineH: CGFloat = 92
    static let laneH: CGFloat = 12
    static let minSegW: CGFloat = 1.5
    static let rowH: CGFloat = 26
    /// Seconds covered by the narrowest drawn segment
    static var minSpan: Double { Double(minSegW) / Double(timelineW) * UsageDetail.window }

    let detail: UsageDetail
    var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
    /// 15-minute bucket under the pointer when no job segment is near it
    var hoveredBucket: Int? { didSet { if hoveredBucket != oldValue { needsDisplay = true } } }
    var onExit: (() -> Void)?

    private let top: CGFloat = 14
    private var timelineY: CGFloat { top + 17 + 4 + 14 + 12 }
    private var rowsY: CGFloat { timelineY + Self.timelineH + 3 + 14 + 14 }

    init(_ detail: UsageDetail, hovered: Int? = nil, hoveredBucket: Int? = nil) {
        self.detail = detail
        self.hovered = hovered
        self.hoveredBucket = hoveredBucket
        let rows = max(detail.groups.count, 1)
        super.init(frame: NSRect(x: 0, y: 0, width: Style.detailWidth, height: 0))
        frame.size.height = rowsY + CGFloat(rows) * Self.rowH + 16
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Geometry

    private func segment(_ i: Int) -> NSRect {
        let j = detail.jobs[i], W = Self.timelineW
        let pps = W / CGFloat(UsageDetail.window)
        let x = min(max(CGFloat(j.start - (detail.now - UsageDetail.window)) * pps, 0), W - Self.minSegW)
        let w = min(max(CGFloat(j.end - j.start) * pps, Self.minSegW), W - x)
        return NSRect(x: Self.pad + x, y: timelineY + CGFloat(detail.lanes[i]) * Self.laneH + 4, width: w, height: 9)
    }

    /// Nearest segment in the lane under the pointer
    func job(at p: NSPoint) -> Int? {
        let lane = Int(floor((p.y - timelineY - 4) / Self.laneH))
        guard lane >= 0, lane < UsageDetail.maxLanes, p.y >= timelineY, p.y <= timelineY + Self.timelineH else { return nil }
        return detail.jobs.indices
            .filter { detail.lanes[$0] == lane && p.x >= segment($0).minX - 2 && p.x <= segment($0).maxX + 2 }
            .min { abs(segment($0).midX - p.x) < abs(segment($1).midX - p.x) }
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        hovered = job(at: p)
        let inside = p.x >= Self.pad && p.x <= Self.pad + Self.timelineW && p.y >= timelineY && p.y <= timelineY + Self.timelineH
        hoveredBucket = hovered == nil && inside
            ? min(UsageDetail.buckets - 1, max(0, Int((p.x - Self.pad) / (Self.timelineW / CGFloat(UsageDetail.buckets)))))
            : nil
    }
    override func mouseExited(with e: NSEvent) { hovered = nil; hoveredBucket = nil; onExit?() }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        let W = bounds.width, P = Self.pad, tw = Self.timelineW
        drawText(detail.project, Style.font(14, .semibold), .labelColor, x: P, y: top, maxW: tw)
        drawSummary(x: P, y: top + 21, maxW: tw)
        guard !detail.jobs.isEmpty else {
            drawText(L("No runs in the last 24 hours"), Style.font(11), .tertiaryLabelColor, x: P, y: timelineY + 4)
            return
        }
        drawTimeline()
        drawText(LF("%d cores", Int(detail.axisMax.rounded())), Style.font(9), .tertiaryLabelColor, x: P + tw, y: timelineY - 12, align: .right)
        drawTicks()
        drawGroups(width: W)
        if let h = hovered, h < detail.jobs.count { drawTooltip(h) } else if let b = hoveredBucket { drawBucketTooltip(b) }
    }

    private func drawSummary(x: CGFloat, y: CGFloat, maxW: CGFloat) {
        let d = detail
        let items: [(String, NSColor)] = [
            (LF("%.1f core-h", d.coreHours), .labelColor),
            (LF("%d runs", d.jobs.count), .secondaryLabelColor),
            (LF("peak %@", fmtMem(d.peakRss)), .secondaryLabelColor),
            (LF("avg wait %@", fmtDur(d.avgWait)), d.avgWait >= 20 ? .systemOrange : .secondaryLabelColor),
            (LF("max %@", fmtDur(d.maxWait)), d.maxWait >= 600 ? .systemRed : .secondaryLabelColor),
        ]
        _ = items.reduce(x) { cx, item in
            guard cx < x + maxW else { return cx }
            return cx + drawText(item.0, Style.mono(11), item.1, x: cx, y: y, maxW: x + maxW - cx) + 10
        }
    }

    private func drawTimeline() {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let P = Self.pad, W = Self.timelineW, H = Self.timelineH
        let area = NSRect(x: P, y: timelineY, width: W, height: H)
        NSColor.labelColor.withAlphaComponent(0.025).setFill()
        NSBezierPath(roundedRect: area, xRadius: 4, yRadius: 4).fill()
        ctx.saveGState()
        NSBezierPath(roundedRect: area, xRadius: 4, yRadius: 4).addClip()
        let bw = W / CGFloat(UsageDetail.buckets)
        let scale = H / CGFloat(max(detail.axisMax, 0.001))
        // this project's average cores per 15 minutes
        NSColor.gray.withAlphaComponent(0.4).setFill()
        for (i, v) in detail.cores.enumerated() where v > 0 {
            let h = max(1, scale * CGFloat(v))
            NSRect(x: P + CGFloat(i) * bw + 0.5, y: timelineY + H - h, width: bw - 1, height: h).fill()
        }
        if hoveredBucket != nil, let b = hoveredBucket {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSRect(x: P + CGFloat(b) * bw, y: timelineY, width: bw, height: H).fill()
        }
        // whole machine on the same scale, as a thin stepped line
        let line = NSBezierPath()
        for (i, v) in detail.machine.enumerated() {
            let y = timelineY + H - min(H, scale * CGFloat(v)) - 0.5
            let x0 = P + CGFloat(i) * bw
            if i == 0 { line.move(to: NSPoint(x: x0, y: y)) } else { line.line(to: NSPoint(x: x0, y: y)) }
            line.line(to: NSPoint(x: x0 + bw, y: y))
        }
        line.lineWidth = 1
        NSColor.labelColor.withAlphaComponent(0.3).setStroke()
        line.stroke()
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        for k in 1...3 { NSRect(x: P + W * CGFloat(k) / 4, y: timelineY, width: 1, height: H).fill() }
        let pps = W / CGFloat(UsageDetail.window)
        for (i, j) in detail.jobs.enumerated() where j.wait >= 60 {
            let seg = segment(i)
            let w = max(Self.minSegW, CGFloat(j.wait) * pps)
            (j.wait >= 600 ? NSColor.systemRed : Style.queue.withAlphaComponent(0.65)).setFill()
            NSRect(x: max(P, seg.minX - w), y: seg.minY + 4, width: min(w, seg.minX - P), height: 2).fill()
        }
        for (i, j) in detail.jobs.enumerated() {
            let seg = segment(i)
            let color: NSColor = j.failed ? .systemRed : (j.interrupted ? NSColor.labelColor.withAlphaComponent(0.22) : NSColor.labelColor.withAlphaComponent(0.6))
            (hovered == i ? NSColor.labelColor : color).setFill()
            NSBezierPath(roundedRect: seg, xRadius: 1, yRadius: 1).fill()
            if hovered == i {
                NSColor.labelColor.setStroke()
                NSBezierPath(roundedRect: seg.insetBy(dx: -0.5, dy: -0.5), xRadius: 1.5, yRadius: 1.5).stroke()
            }
        }
        ctx.restoreGState()
    }

    private func drawTicks() {
        let P = Self.pad, W = Self.timelineW, y = timelineY + Self.timelineH + 3
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let start = detail.now - UsageDetail.window
        for k in 0...4 {
            let x = P + W * CGFloat(k) / 4
            if k == 4 { drawText(L("now"), Style.font(10), .tertiaryLabelColor, x: x, y: y, align: .right); continue }
            let label = f.string(from: Date(timeIntervalSince1970: start + Double(k) * 21600))
            let w = (label as NSString).size(withAttributes: [.font: Style.mono(10)]).width
            drawText(label, Style.mono(10), .tertiaryLabelColor, x: k == 0 ? x : x - w / 2, y: y)
        }
    }

    private func drawGroups(width W: CGFloat) {
        let P = Self.pad, R = W - P
        let maxCore = max(detail.groups.map(\.coreHours).max() ?? 0, 0.0001)
        let (xRuns, xCore, xAvg) = (P + 178, P + 282, P + 344)
        for (i, g) in detail.groups.enumerated() {
            let y = rowsY + CGFloat(i) * Self.rowH
            NSColor.separatorColor.withAlphaComponent(0.5).setFill()
            NSRect(x: P, y: y, width: R - P, height: 0.5).fill()
            drawText(g.prefix, .monospacedSystemFont(ofSize: 11, weight: .regular), .labelColor, x: P, y: y + 6, maxW: 124)
            drawText(LF("%d runs", g.runs), Style.mono(11), .secondaryLabelColor, x: xRuns, y: y + 6, align: .right)
            let coreW = drawText(LF("%.1f core-h", g.coreHours), Style.mono(11), .secondaryLabelColor, x: xCore, y: y + 6, align: .right)
            let barW = max(2, CGFloat(g.coreHours / maxCore) * 28)
            Style.cpu.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: NSRect(x: xCore - coreW - 6 - barW, y: y + 11.5, width: barW, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
            drawText(fmtDur(g.avgDuration), Style.mono(11), .tertiaryLabelColor, x: xAvg, y: y + 6, align: .right)
            if g.fails > 0 { drawText(LF("%d failed", g.fails), Style.mono(11), .systemRed, x: R, y: y + 6, align: .right) }
        }
    }

    private func drawTooltip(_ i: Int) {
        let j = detail.jobs[i], seg = segment(i)
        let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss"
        let rcLine: (String, NSColor) = {
            if j.running { return (L("running"), NSColor.white.withAlphaComponent(0.7)) }
            let rc = j.rc.map(String.init) ?? "—"
            if j.failed { return ("rc \(rc) · " + L("failed"), NSColor(srgbRed: 1, green: 0.41, blue: 0.38, alpha: 1)) }
            if j.interrupted { return ("rc \(rc) · " + L("interrupted"), NSColor(white: 0.78, alpha: 1)) }
            return ("rc 0", NSColor.white.withAlphaComponent(0.7))
        }()
        let dim = NSColor.white.withAlphaComponent(0.7)
        let cmd = j.cmd.count > 120 ? String(j.cmd.prefix(119)) + "…" : j.cmd
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byCharWrapping
        let cmdAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.white, .paragraphStyle: para]
        let boxW: CGFloat = 220, inner = boxW - 20
        let cmdH = ceil((cmd as NSString).boundingRect(with: NSSize(width: inner, height: 200), options: .usesLineFragmentOrigin, attributes: cmdAttrs).height)
        let boxH = 8 + cmdH + 4 + 16 * 3 + 8
        let x = Self.pad + min(max(seg.midX - Self.pad - boxW / 2, 0), Self.timelineW - boxW)
        let y = timelineY + Self.timelineH + 12
        let box = NSRect(x: x, y: y, width: boxW, height: boxH)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.25); shadow.shadowBlurRadius = 9; shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.set()
        NSColor(srgbRed: 40 / 255, green: 40 / 255, blue: 42 / 255, alpha: 0.96).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
        (cmd as NSString).draw(with: NSRect(x: x + 10, y: y + 8, width: inner, height: cmdH), options: .usesLineFragmentOrigin, attributes: cmdAttrs)
        var ly = y + 8 + cmdH + 4
        let line1 = LF("%@ start · wait %@ · run %@", clock.string(from: Date(timeIntervalSince1970: j.start)), fmtDur(j.wait), j.running ? "…" : fmtDur(j.end - j.start))
        let line2 = LF("peak %.1f cores · %@", j.peakCpu / 100, fmtMem(j.peakRss))
        for (text, color) in [(line1, dim), (line2, dim), (rcLine.0, rcLine.1)] {
            drawText(text, Style.font(11), color, x: x + 10, y: ly, maxW: inner)
            ly += 16
        }
    }

    private func drawBucketTooltip(_ b: Int) {
        let d = detail, bw = Self.timelineW / CGFloat(UsageDetail.buckets)
        let clock = DateFormatter(); clock.dateFormat = "HH:mm"
        let t0 = d.now - UsageDetail.window + Double(b) * 900
        let range = clock.string(from: Date(timeIntervalSince1970: t0)) + "–" + clock.string(from: Date(timeIntervalSince1970: t0 + 900))
        let lines = [
            (range, NSColor.white),
            (LF("project avg %.1f cores", d.cores[b]), NSColor.white.withAlphaComponent(0.7)),
            (LF("machine avg %.1f / %d cores", d.machine[b], d.ncpu), NSColor.white.withAlphaComponent(0.7)),
            (LF("%d runs started", d.jobCount(bucket: b)), NSColor.white.withAlphaComponent(0.7)),
        ]
        let boxW: CGFloat = 190, boxH: CGFloat = 8 + 16 * 4 + 8
        let mid = Self.pad + (CGFloat(b) + 0.5) * bw
        let x = Self.pad + min(max(mid - Self.pad - boxW / 2, 0), Self.timelineW - boxW)
        let y = timelineY + Self.timelineH + 12
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.25); shadow.shadowBlurRadius = 9; shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.set()
        NSColor(srgbRed: 40 / 255, green: 40 / 255, blue: 42 / 255, alpha: 0.96).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: boxW, height: boxH), xRadius: 8, yRadius: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
        for (i, l) in lines.enumerated() {
            drawText(l.0, i == 0 ? Style.mono(11) : Style.font(11), l.1, x: x + 10, y: y + 8 + CGFloat(i) * 16, maxW: boxW - 20)
        }
    }
}
