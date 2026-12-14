// HeavyLock: menu bar monitor for the `heavy` gate.
//   HeavyLock                       run in the menu bar
//   HeavyLock --snapshot <dir> [--demo] [--queued] [--memory]   render the panels to PNG files and exit
//   HeavyLock --probe              print what the menu gets from heavyd over IPC as JSON, then exit (read only)
//   HeavyLock --selftest            open the panel, hover the first job, print window frames and exit
//   HeavyLock --register-login | --unregister-login   toggle launch at login (install / uninstall scripts)
// SPDX-License-Identifier: MIT
import HeavyCore
import HeavyIPCClient
import AppKit
import SwiftUI

func snapshotPNG(_ view: NSView, appearance: NSAppearance.Name, to url: URL) {
    let container = FlippedView(frame: view.frame)
    container.wantsLayer = true
    container.appearance = NSAppearance(named: appearance)
    let bg = NSView(frame: view.bounds)
    bg.wantsLayer = true
    container.addSubview(bg)
    view.frame.origin = .zero
    container.addSubview(view)
    container.appearance!.performAsCurrentDrawingAppearance {
        bg.layer?.backgroundColor = (appearance == .darkAqua ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.93, alpha: 1)).cgColor
    }
    guard let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) else { return }
    container.cacheDisplay(in: container.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: url)
}

/// One IPC status read for the command-line modes (they run before the run loop starts)
func fetchSync(_ link: HeavyIPCLink) -> LinkOutcome {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var outcome: LinkOutcome = .unavailable(.noDaemon)
    _Concurrency.Task {
        outcome = await link.fetch()
        done.signal()
    }
    done.wait()
    return outcome
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    let dir = URL(fileURLWithPath: args[i + 1])
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let c = Controller()
    let s: Snapshot
    if args.contains("--demo") {
        s = Demo.snapshot(queued: args.contains("--queued"), memory: args.contains("--memory"))
    } else {
        // same order as the live menu: heavyd over IPC first, the app's own sampler otherwise
        switch fetchSync(c.link) {
        case .status(let status):
            var seen = FirstSeen()
            s = IPCMenu.snapshot(from: status, now: Date().timeIntervalSince1970, ncpu: ProcessInfo.processInfo.activeProcessorCount, firstSeen: &seen)
        case .unavailable(let reason):
            c.hint = IPCMenu.hint(for: reason, heartbeatLive: false)
            _ = c.sampler.tick()
            Thread.sleep(forTimeInterval: 1)
            s = c.sampler.tick()
        }
    }
    c.snap = s
    for (name, ap) in [("dark", NSAppearance.Name.darkAqua), ("light", NSAppearance.Name.aqua)] {
        snapshotPNG(c.content(s), appearance: ap, to: dir.appendingPathComponent("main-\(name).png"))
        if let t = s.wip.first { snapshotPNG(DetailView(t, now: s.now), appearance: ap, to: dir.appendingPathComponent("detail-\(name).png")) }
        if let u = s.usage.first {
            let d = args.contains("--demo") ? Demo.usageDetail(u.project, now: s.now) : c.sampler.usageDetail(project: u.project, now: s.now, ncpu: s.ncpu, minSpan: UsageDetailView.minSpan)
            snapshotPNG(UsageDetailView(d), appearance: ap, to: dir.appendingPathComponent("usage-\(name).png"))
            // tooltip on the failed job with the longest run, or the longest job
            let pick = d.jobs.indices.filter { d.jobs[$0].failed }.max { d.jobs[$0].end - d.jobs[$0].start < d.jobs[$1].end - d.jobs[$1].start }
                ?? d.jobs.indices.max { d.jobs[$0].end - d.jobs[$0].start < d.jobs[$1].end - d.jobs[$1].start }
            snapshotPNG(UsageDetailView(d, hovered: pick), appearance: ap, to: dir.appendingPathComponent("usage-tip-\(name).png"))
            let busiest = d.cores.indices.max { d.cores[$0] < d.cores[$1] } ?? 0
            snapshotPNG(UsageDetailView(d, hoveredBucket: busiest), appearance: ap, to: dir.appendingPathComponent("usage-bucket-\(name).png"))
        }
    }
    for (name, ap) in [("dark", NSAppearance.Name.darkAqua), ("light", NSAppearance.Name.aqua)] {
        let v = NSHostingView(rootView: SettingsView(model: SettingsModel(), firstRun: true))
        v.frame.size = v.fittingSize
        snapshotPNG(v, appearance: ap, to: dir.appendingPathComponent("settings-\(name).png"))
    }
    NSStatusBar.system.removeStatusItem(c.statusItem)
    print("ok wip=\(s.wip.count) queue=\(s.queue.count)")
    exit(0)
}

// read-only: one status over IPC, mapped the same way the menu does, printed as JSON
if args.contains("--probe") {
    var result: [String: Any]
    switch fetchSync(HeavyIPCLink()) {
    case .status(let status):
        var seen = FirstSeen()
        let snap = IPCMenu.snapshot(from: status, now: Date().timeIntervalSince1970, ncpu: ProcessInfo.processInfo.activeProcessorCount, firstSeen: &seen)
        result = IPCMenu.probe(snap, source: "ipc")
    case .unavailable(let reason):
        result = ["source": "none", "reason": "\(reason)"]
    }
    let data = (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])) ?? Data()
    print(String(decoding: data, as: UTF8.self))
    exit(result["source"] as? String == "ipc" ? 0 : 1)
}

// used by install.sh / uninstall.sh
if args.contains("--unregister-login") {
    try? Integration.setLaunchAtLogin(false)
    exit(0)
}
if args.contains("--register-login") { try? Integration.setLaunchAtLogin(true) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = Controller()
controller.onSettings = { SettingsWindow.shared.show() }
_ = Updater.shared
controller.start()
if !FileManager.default.fileExists(atPath: HeavyConfig.path) && !args.contains("--selftest") {
    // first launch: write a config with the default level, then show the setup guide
    try? HeavyConfig.set("AGENT_MODE", AgentMode.guide.rawValue)
    DispatchQueue.main.async { SettingsWindow.shared.show(firstRun: true) }
}
if args.contains("--selftest") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
        controller.toggle()
        print("statusItem", controller.statusItem.button?.window?.frame ?? .zero)
        print("panel", controller.panel.frame, "visible", controller.panel.isVisible)
        let rows = (controller.panel.contentView?.subviews.first?.subviews ?? []).compactMap { $0 as? RowView }
        if let r = rows.first(where: { if case .running = $0.kind { return true } else { return false } }) {
            controller.hover(r, true)
            print("row", r.window?.convertToScreen(r.convert(r.bounds, to: nil)) ?? .zero)
            print("detail", controller.detail.frame, "visible", controller.detail.isVisible)
        }
        print("screen", controller.panel.screen?.visibleFrame ?? .zero)
        // 24-hour usage rows: open each project's detail, compare it with the row, print the query time
        guard let snap = controller.snap, let uv = controller.usageView else { exit(0) }
        func check(_ i: Int) {
            guard i < snap.usage.count else { exit(0) }
            let u = snap.usage[i]
            controller.shownUsage = u.project
            controller.usageCache = nil
            controller.openUsage(u.project, anchorTop: controller.panel.frame.maxY) { d in
                print(String(format: "usage %@: row core-h %.2f runs %d | detail core-h %.2f jobs %d groups %d lanes %d | %.1f ms",
                             u.project, u.core_hours, u.runs, d.coreHours, d.jobs.count, d.groups.count,
                             (d.lanes.max() ?? -1) + 1, controller.lastUsageMs))
                print("   ", d.groups.map { "\($0.prefix)×\($0.runs)" }.joined(separator: ", "))
                if i == 0 { print("usage detail", controller.detail.frame, "visible", controller.detail.isVisible, "view", uv.frame.size) }
                check(i + 1)
            }
        }
        check(0)
        return
    }
}
app.run()
