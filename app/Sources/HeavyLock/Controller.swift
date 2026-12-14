// Status item, panel lifecycle and hover handling.
// SPDX-License-Identifier: MIT
import AppKit
import HeavyCore
import HeavyIPCClient

final class Controller: NSObject {
    let statusItem = NSStatusBar.system.statusItem(withLength: 40)
    let panel = PanelWindow(width: Style.panelWidth)
    let detail = PanelWindow(width: Style.detailWidth)
    var snap: Snapshot?
    var hoveredKey: String?
    var monitors: [Any] = []
    let queue = DispatchQueue(label: "heavylock.data")
    let sampler = Sampler()
    /// Only touched on `queue`
    private var daemonSampling = false
    /// Talks to heavyd over its socket; while it answers the app does not read files or sample at all
    let link = HeavyIPCLink(clientVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    /// Only touched on `queue`
    private var lastIPC: (snapshot: Snapshot, at: Double)?
    var hint: DaemonHint?
    var onSettings: (() -> Void)?
    /// While the panel is open every row keeps its place: jobs are keyed by pid (a queued and a running
    /// heavy share the same pid), usage rows by project name
    var taskSlots: [Int?] = []
    var usageSlots: [String?] = []
    var iconState: [Int] = []
    /// Project whose 24-hour detail is open or pending (the row stays highlighted)
    var shownUsage: String?
    weak var usageView: UsageView?
    var usageTimer: DispatchWorkItem?
    /// Last detail query, reused for 5 s so moving between rows does not hit the database every time
    var usageCache: (detail: UsageDetail, at: Double)?
    var lastUsageMs: Double = 0

    func start() {
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggle)
        statusItem.button?.image = gridIcon(running: 0, waiting: 0, ready: 8, cap: 8, tint: nil)
        statusItem.button?.imagePosition = .imageOnly
        refresh()
        link.startEvents { [weak self] _ in self?.refresh() }   // a queue-timeout event refreshes the menu at once
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
    }

    func refresh() {
        _Concurrency.Task { [weak self] in
            guard let self else { return }
            let outcome = await self.link.fetch()
            self.queue.async { self.finishRefresh(outcome) }
        }
    }

    /// On `queue`. IPC is the only source while heavyd is there; the old paths (snapshot file, own sampling) run
    /// only when heavyd is absent.
    private func finishRefresh(_ outcome: LinkOutcome) {
        let now = Date().timeIntervalSince1970
        let ncpu = ProcessInfo.processInfo.activeProcessorCount
        let s: Snapshot
        var hint: DaemonHint?
        switch outcome {
        case .status(let status):
            s = IPCMenu.snapshot(from: status, now: now, ncpu: ncpu)
            lastIPC = (s, now)
            daemonSampling = true
            sampler.releaseWriterLock()   // heavyd owns stats.db
        case .unavailable(let failure):
            let heartbeatLive = DaemonLink.liveHeartbeat(state: sampler.state) != nil
            switch IPCMenu.source(after: failure, heartbeatLive: heartbeatLive, lastAt: lastIPC?.at) {
            case .held(let held):
                s = lastIPC?.snapshot ?? IPCMenu.placeholder(now: now, ncpu: ncpu)
                hint = held
                daemonSampling = true
                sampler.releaseWriterLock()
            case .legacy:
                lastIPC = nil
                if daemonSampling { sampler.resetBaseline(); daemonSampling = false }
                s = sampler.tick()
                hint = .install
            }
        }
        DispatchQueue.main.async { self.hint = hint; self.apply(s) }
    }

    func apply(_ s: Snapshot) {
        snap = s
        let run = min(s.wip.count, s.cap)
        let wait = min(s.queue.count, s.cap - run)
        let free = s.cap - run - wait
        let tint: NSColor? = s.oldest_wait > 600 ? .systemRed : (s.warn && s.oldest_wait > 60 ? .systemOrange : nil)
        let ready = min(free, readySlots(s))
        let state = [run, wait, ready, s.cap, tint == nil ? 0 : (tint == .systemRed ? 2 : 1)]
        if state != iconState {
            iconState = state
            statusItem.button?.image = gridIcon(running: run, waiting: wait, ready: ready, cap: s.cap, tint: tint)
        }
        if panel.isVisible { rebuild() }
    }

    var blocked: Bool { ["busy", "queued", "late"].contains(snap?.level ?? "") }

    /// How many more jobs would start right now: 0 when held back, otherwise the free cores divided by the
    /// per-job warm-up reservation the gate uses (at least 1)
    func readySlots(_ s: Snapshot) -> Int {
        if ["busy", "queued", "late"].contains(s.level) { return 0 }
        return max(1, Int((Double(s.limit) - s.busy - s.warm_cores) / max(s.warm_per_job, 1)))
    }

    /// Keep surviving keys in place, free the slots of vanished ones, put new keys in the first free slot
    func assign<K: Equatable>(_ old: [K?], _ current: [K], count: Int) -> [K?] {
        var slots: [K?] = old.count == count ? old.map { k in k.flatMap { current.contains($0) ? $0 : nil } } : Array(repeating: nil, count: count)
        for k in current where !slots.contains(where: { $0 == k }) {
            guard let i = slots.firstIndex(where: { $0 == nil }) else { break }
            slots[i] = k
        }
        return slots
    }

    func content(_ s: Snapshot) -> FlippedView {
        var views: [NSView] = [SummaryView(s)]
        views.append(HeaderView(LF("Running %d    Queued %d", s.wip.count, s.queue.count)))
        // the job area always has `cap` rows: running first, then queued; overflow is only counted in the header
        taskSlots = assign(taskSlots, s.wip.map(\.pid) + s.queue.map(\.pid), count: s.cap)
        let free = taskSlots.filter { $0 == nil }.count
        let ready = min(free, readySlots(s))
        var emptyIndex = 0
        for pid in taskSlots {
            let r: RowView
            if let pid, let t = s.wip.first(where: { $0.pid == pid }) {
                r = RowView(.running(t), now: s.now)
                r.onClick = { revealInFinder(t.cwd) }
                r.hovered = hoveredKey == t.key
            } else if let pid, let w = s.queue.first(where: { $0.pid == pid }) {
                r = RowView(.waiting(w), now: s.now)
                r.onClick = { revealInFinder(w.cwd) }
            } else {
                r = RowView(.empty(blocked: emptyIndex >= ready), now: s.now)
                emptyIndex += 1
            }
            r.onHover = { [weak self] row, inside in self?.hover(row, inside) }
            views.append(r)
        }
        usageSlots = assign(usageSlots, s.usage.map(\.project), count: UsageView.rows)
        let usageRows = UsageView(usageSlots.map { name in name.flatMap { n in s.usage.first { $0.project == n } } }, highlighted: shownUsage)
        usageRows.onHover = { [weak self] view, u, i in self?.hoverUsage(view, u, i) }
        usageRows.onLeave = { [weak self] in self?.leaveUsage() }
        usageView = usageRows
        views.append(usageRows)
        if let hint { views.append(HintView(IPCMenu.hintText(hint))) }
        let footer = FooterView()
        footer.onOpenLogs = { [weak self] in NSWorkspace.shared.open(URL(fileURLWithPath: self?.sampler.state ?? home)) }
        footer.onSettings = { [weak self] in self?.close(); self?.onSettings?() }
        footer.onQuit = { NSApp.terminate(nil) }
        views.append(footer)
        return stack(views, width: Style.panelWidth)
    }

    func rebuild() {
        guard let s = snap, let fx = panel.contentView else { return }
        fx.subviews.forEach { $0.removeFromSuperview() }
        let body = content(s)
        fx.addSubview(body)
        let top = panel.frame.maxY
        var frame = panel.frame
        frame.size.height = body.frame.height
        frame.origin.y = top - frame.height
        panel.setFrame(frame, display: true)
        body.frame.origin = .zero
        if let key = hoveredKey, !key.hasPrefix("usage:") {
            if let t = s.wip.first(where: { $0.key == key }) { showDetail(t, anchorTop: detail.frame.maxY) }
            else { detail.orderOut(nil); hoveredKey = nil }
        }
    }

    @objc func toggle() {
        if panel.isVisible { close(); return }
        guard let s = snap, let button = statusItem.button, let win = button.window else { refresh(); return }
        taskSlots = []
        usageSlots = []
        let body = content(s)
        panel.contentView?.subviews.forEach { $0.removeFromSuperview() }
        panel.contentView?.addSubview(body)
        let anchor = win.frame
        let screen = win.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        var x = anchor.maxX - Style.panelWidth
        x = min(max(x, screen.minX + 6), screen.maxX - Style.panelWidth - 6)
        panel.setFrame(NSRect(x: x, y: anchor.minY - body.frame.height - 4, width: Style.panelWidth, height: body.frame.height), display: true)
        body.frame.origin = .zero
        panel.orderFrontRegardless()
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.close() } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            if e.keyCode == 53 { self?.close(); return nil }
            return e
        } as Any)
    }

    func close() {
        panel.orderOut(nil)
        detail.orderOut(nil)
        hoveredKey = nil
        usageTimer?.cancel()
        shownUsage = nil
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
    }

    func hover(_ row: RowView, _ inside: Bool) {
        guard case .running(let t) = row.kind else {
            if inside {
                usageTimer?.cancel(); shownUsage = nil; usageView?.highlighted = nil
                detail.orderOut(nil); hoveredKey = nil
            }
            return
        }
        if inside {
            usageTimer?.cancel()
            shownUsage = nil
            usageView?.highlighted = nil
            hoveredKey = t.key
            let rowTop = row.window?.convertToScreen(row.convert(row.bounds, to: nil)).maxY ?? panel.frame.maxY
            showDetail(t, anchorTop: rowTop + 8)
        } else if hoveredKey == t.key {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.hoveredKey == t.key else { return }
                let mouse = NSEvent.mouseLocation
                if !self.panel.frame.contains(mouse) { self.detail.orderOut(nil); self.hoveredKey = nil }
            }
        }
    }

    // MARK: 24-hour usage detail

    /// Pointer over a usage row: open that project's detail after a short delay (same delay when switching rows)
    func hoverUsage(_ view: UsageView, _ usage: Usage?, _ row: Int) {
        guard let usage else {
            usageTimer?.cancel(); closeUsage()
            return
        }
        guard shownUsage != usage.project else { return }
        if let key = hoveredKey, !key.hasPrefix("usage:") { detail.orderOut(nil); hoveredKey = nil }
        usageTimer?.cancel()
        shownUsage = usage.project
        view.highlighted = usage.project
        let rect = view.rowRect(row)
        let anchorTop = view.window?.convertToScreen(view.convert(rect, to: nil)).maxY ?? panel.frame.maxY
        let name = usage.project
        let work = DispatchWorkItem { [weak self] in self?.openUsage(name, anchorTop: anchorTop + 8) }
        usageTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Pointer left the usage rows: keep the detail while the pointer is on it, close it otherwise
    func leaveUsage() {
        usageTimer?.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.closeUsageUnlessHovered() }
    }

    func closeUsageUnlessHovered() {
        guard shownUsage != nil else { return }
        let mouse = NSEvent.mouseLocation
        let usageRect = usageView.flatMap { v in v.window?.convertToScreen(v.convert(v.bounds, to: nil)) } ?? .zero
        if detail.isVisible && detail.frame.insetBy(dx: -4, dy: -4).contains(mouse) { return }
        if usageRect.contains(mouse) { return }
        closeUsage()
    }

    func closeUsage() {
        guard shownUsage != nil else { return }
        shownUsage = nil
        usageView?.highlighted = nil
        if hoveredKey?.hasPrefix("usage:") == true { detail.orderOut(nil); hoveredKey = nil }
    }

    /// Query (background, cached for 5 s) and show the detail of one project
    func openUsage(_ name: String, anchorTop: CGFloat, completion: ((UsageDetail) -> Void)? = nil) {
        let nowTs = Date().timeIntervalSince1970
        let show: (UsageDetail) -> Void = { [weak self] d in
            guard let self, self.shownUsage == name else { return }
            self.hoveredKey = "usage:" + name
            let v = UsageDetailView(d)
            v.onExit = { [weak self] in self?.leaveUsage() }
            self.present(v, anchorTop: anchorTop)
            completion?(d)
        }
        if let c = usageCache, c.detail.project == name, nowTs - c.at < 5 { show(c.detail); return }
        let ncpu = snap?.ncpu ?? 1
        queue.async {
            let d = self.sampler.usageDetail(project: name, now: nowTs, ncpu: ncpu, minSpan: UsageDetailView.minSpan)
            DispatchQueue.main.async {
                self.usageCache = (d, nowTs)
                self.lastUsageMs = d.queryMs
                show(d)
            }
        }
    }

    func showDetail(_ t: Task, anchorTop: CGFloat) {
        guard let s = snap, t.cpu >= 0 else { return }   // IPC jobs carry no CPU or memory history to chart
        present(DetailView(t, now: s.now), anchorTop: anchorTop)
    }

    /// The detail panel opens on the left of the main panel (right only when there is no room), aligned with the hovered row
    func present(_ v: FlippedView, anchorTop: CGFloat) {
        detail.contentView?.subviews.forEach { $0.removeFromSuperview() }
        detail.contentView?.addSubview(v)
        let screen = panel.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        var x = panel.frame.minX - Style.detailWidth - 6
        if x < screen.minX + 6 { x = panel.frame.maxX + 6 }
        var top = min(anchorTop, panel.frame.maxY)
        top = max(top, screen.minY + v.frame.height + 6)
        detail.setFrame(NSRect(x: x, y: top - v.frame.height, width: Style.detailWidth, height: v.frame.height), display: true)
        detail.orderFrontRegardless()
    }
}

/// Show a job's folder in Finder without opening it: the path comes from the log and may be a package or app.
func revealInFinder(_ path: String) {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return }
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
}
