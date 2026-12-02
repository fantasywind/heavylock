// HeavyLock: menu bar monitor for the `heavy` gate.
//   HeavyLock                       run in the menu bar
//   HeavyLock --snapshot <dir> [--demo] [--queued]   render the panels to PNG files and exit
//   HeavyLock --selftest            open the panel, hover the first job, print window frames and exit
//   HeavyLock --register-login | --unregister-login   toggle launch at login (install / uninstall scripts)
// SPDX-License-Identifier: MIT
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

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    let dir = URL(fileURLWithPath: args[i + 1])
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let c = Controller()
    let s: Snapshot
    if args.contains("--demo") {
        s = Demo.snapshot(queued: args.contains("--queued"))
    } else {
        _ = c.sampler.tick()
        Thread.sleep(forTimeInterval: 1)
        s = c.sampler.tick()
    }
    c.snap = s
    for (name, ap) in [("dark", NSAppearance.Name.darkAqua), ("light", NSAppearance.Name.aqua)] {
        snapshotPNG(c.content(s), appearance: ap, to: dir.appendingPathComponent("main-\(name).png"))
        if let t = s.wip.first { snapshotPNG(DetailView(t, now: s.now), appearance: ap, to: dir.appendingPathComponent("detail-\(name).png")) }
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
        exit(0)
    }
}
app.run()
