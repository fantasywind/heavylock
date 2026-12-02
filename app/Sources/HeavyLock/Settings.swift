// Settings window, also shown on first launch as the setup guide.
// SPDX-License-Identifier: MIT
import AppKit
import Sparkle
import SwiftUI

/// Sparkle is started only when the bundle carries a public EdDSA key (release builds); source builds update with git.
final class Updater {
    static let shared = Updater()
    let controller: SPUStandardUpdaterController?
    private init() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        controller = key.isEmpty ? nil : SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }
    var available: Bool { controller != nil }
    var automatic: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }
    func check() { NSApp.activate(ignoringOtherApps: true); controller?.checkForUpdates(nil) }
}

final class SettingsModel: ObservableObject {
    @Published var mode: AgentMode = HeavyConfig.load().agentMode
    @Published var pluginInstalled = Integration.pluginInstalled
    @Published var blockInstalled = Integration.blockInstalled
    @Published var cli = Integration.cliState
    @Published var launchAtLogin = Integration.launchAtLogin
    @Published var autoUpdate = Updater.shared.automatic
    @Published var busy = false
    @Published var note = ""

    func refresh() {
        mode = HeavyConfig.load().agentMode
        pluginInstalled = Integration.pluginInstalled
        blockInstalled = Integration.blockInstalled
        cli = Integration.cliState
        launchAtLogin = Integration.launchAtLogin
    }

    func setMode(_ m: AgentMode) {
        do { try HeavyConfig.set("AGENT_MODE", m.rawValue); mode = m; note = "" } catch { note = error.localizedDescription }
    }

    func run(_ work: @escaping () -> String?) {
        busy = true
        DispatchQueue.global().async {
            let result = work()
            DispatchQueue.main.async { self.busy = false; self.note = result ?? ""; self.refresh() }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    let firstRun: Bool

    var body: some View {
        Form {
            if firstRun {
                Section {
                    Text(L("setup.intro")).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section(L("Claude Code integration")) {
                Picker(L("Level"), selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(AgentMode.allCases) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(m.level)  \(m.title)").fontWeight(.medium)
                            Text(m.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .tag(m)
                    }
                }
                .pickerStyle(.radioGroup)
                if model.mode.needsHooks && !model.pluginInstalled {
                    Label(L("This level needs the Claude Code plugin, which runs its hooks."), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if model.mode == .guide && !model.pluginInstalled && !model.blockInstalled {
                    Label(L("Add the CLAUDE.md block or the plugin so Claude Code knows about heavy."), systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                LabeledContent(L("Plugin")) {
                    HStack {
                        Text(model.pluginInstalled ? L("Installed") : L("Not installed")).foregroundStyle(.secondary)
                        Button(model.pluginInstalled ? L("Uninstall") : L("Install")) {
                            let installed = model.pluginInstalled
                            model.run {
                                let r = installed ? Integration.uninstallPlugin() : Integration.installPlugin()
                                return r.ok ? nil : r.output
                            }
                        }
                        .disabled(model.busy || !Integration.claudeAvailable)
                    }
                }
                LabeledContent(L("CLAUDE.md block")) {
                    HStack {
                        Text(model.blockInstalled ? L("Added") : L("Not added")).foregroundStyle(.secondary)
                        Button(model.blockInstalled ? L("Remove") : L("Add")) {
                            let on = !model.blockInstalled
                            model.run { (try? Integration.setBlock(on)) == nil ? L("Could not update ~/.claude/CLAUDE.md.") : nil }
                        }
                        .disabled(model.busy)
                    }
                }
            }
            Section(L("Command line")) {
                LabeledContent("heavy") {
                    HStack {
                        switch model.cli {
                        case .linked: Text(Integration.cliLink).foregroundStyle(.secondary)
                        case .otherInstall(let path): Text(LF("Using %@", path)).foregroundStyle(.secondary)
                        case .missing: Text(L("Not installed")).foregroundStyle(.secondary)
                        }
                        if case .linked = model.cli {} else {
                            Button(L("Install")) { model.run { (try? Integration.linkCLI()) == nil ? L("Could not create ~/.local/bin/heavy.") : nil } }
                                .disabled(model.busy || Integration.bundledCLI == nil)
                        }
                    }
                }
                Button(L("Open config file")) {
                    if !FileManager.default.fileExists(atPath: HeavyConfig.path) { try? HeavyConfig.set("AGENT_MODE", model.mode.rawValue) }
                    NSWorkspace.shared.open(URL(fileURLWithPath: HeavyConfig.path))
                }
            }
            Section(L("General")) {
                Toggle(L("Open at login"), isOn: Binding(get: { model.launchAtLogin }, set: { on in
                    model.run { (try? Integration.setLaunchAtLogin(on)) == nil ? L("Could not change the login item.") : nil }
                }))
                if Updater.shared.available {
                    Toggle(L("Check for updates automatically"), isOn: Binding(get: { model.autoUpdate }, set: { model.autoUpdate = $0; Updater.shared.automatic = $0 }))
                    Button(L("Check for Updates…")) { Updater.shared.check() }
                }
            }
            if !model.note.isEmpty {
                Text(model.note).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { model.refresh() }
    }
}

final class SettingsWindow {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    private let model = SettingsModel()

    func show(firstRun: Bool = false) {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model, firstRun: firstRun)))
            w.title = firstRun ? L("Set up HeavyLock") : L("HeavyLock Settings")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        model.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
