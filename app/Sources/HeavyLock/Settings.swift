// Settings window, also shown on first launch as the setup guide.
// SPDX-License-Identifier: MIT
import HeavyCore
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
    @Published var claudeAvailable = Integration.claudeAvailable
    @Published var launchAtLogin = Integration.launchAtLogin
    @Published var autoUpdate = Updater.shared.automatic
    @Published var busy = false
    @Published var note = ""

    func refresh() {
        mode = HeavyConfig.load().agentMode
        pluginInstalled = Integration.pluginInstalled
        blockInstalled = Integration.blockInstalled
        cli = Integration.cliState
        claudeAvailable = Integration.claudeAvailable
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
                        HStack(spacing: 8) {
                            Text("\(m.level)  \(m.title)").fontWeight(.medium)
                            Text(m.tagline).foregroundStyle(.secondary)
                        }
                        .tag(m)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                Text(model.mode.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section(LF("What %@ needs", "\(model.mode.level) \(model.mode.title)")) {
                ComponentRow(
                    title: L("CLAUDE.md block"),
                    subtitle: L("component.block"),
                    need: model.mode.blockNeed,
                    installed: model.blockInstalled,
                    attention: !model.blockInstalled && model.mode == .guide && !model.pluginInstalled,
                    actionTitle: model.blockInstalled ? L("Remove") : L("Add"),
                    disabled: model.busy
                ) {
                    let on = !model.blockInstalled
                    model.run { (try? Integration.setBlock(on)) == nil ? L("Could not update ~/.claude/CLAUDE.md.") : nil }
                }
                ComponentRow(
                    title: L("Claude Code plugin"),
                    subtitle: model.claudeAvailable || model.pluginInstalled ? L("component.plugin") : L("component.plugin.noclaude"),
                    need: model.mode.pluginNeed,
                    installed: model.pluginInstalled,
                    attention: !model.pluginInstalled && model.mode.needsHooks,
                    actionTitle: model.pluginInstalled ? L("Uninstall") : L("Install"),
                    disabled: model.busy || !model.claudeAvailable
                ) {
                    let installed = model.pluginInstalled
                    model.run {
                        let r = installed ? Integration.uninstallPlugin() : Integration.installPlugin()
                        return r.ok ? nil : r.output
                    }
                }
                StatusRow(mode: model.mode, block: model.blockInstalled, plugin: model.pluginInstalled, busy: model.busy)
                if !model.note.isEmpty {
                    Text(model.note).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            Section(L("Command line")) {
                LabeledContent("heavy") {
                    HStack {
                        switch model.cli {
                        case .linked: Text(Integration.cliLink).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(Integration.cliLink)
                        case .otherInstall(let path): Text(LF("Using %@", path)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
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
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { model.refresh() }
    }
}

/// How much a level depends on a component.
enum Need {
    case required, recommended, optional, unneeded
    var label: String {
        switch self {
        case .required: return L("Required")
        case .recommended: return L("Recommended")
        case .optional: return L("Optional")
        case .unneeded: return L("Not needed")
        }
    }
    var color: Color {
        switch self {
        case .required: return .orange
        case .recommended: return .accentColor
        case .optional, .unneeded: return .secondary
        }
    }
}

extension AgentMode {
    var blockNeed: Need { self == .off ? .unneeded : .recommended }
    var pluginNeed: Need {
        switch self {
        case .off: return .unneeded
        case .guide: return .optional
        default: return .required
        }
    }
    /// L1 works with either piece of guidance; L2–L4 cannot work without the plugin's hooks.
    func ready(block: Bool, plugin: Bool) -> Bool {
        switch self {
        case .off: return true
        case .guide: return block || plugin
        default: return plugin
        }
    }
}

struct NeedTag: View {
    let need: Need
    var body: some View {
        Text(need.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(need.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(need.color.opacity(0.14), in: Capsule())
    }
}

struct ComponentRow: View {
    let title: String
    let subtitle: String
    let need: Need
    let installed: Bool
    /// missing and needed for the selected level
    let attention: Bool
    let actionTitle: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: installed ? "checkmark.circle.fill" : attention ? "exclamationmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(installed ? Color.green : attention ? Color.orange : Color.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.medium)
                    NeedTag(need: need)
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 12)
            if attention {
                Button(actionTitle, action: action).buttonStyle(.borderedProminent).disabled(disabled)
            } else {
                Button(actionTitle, action: action).disabled(disabled)
            }
        }
        .padding(.vertical, 2)
    }
}

struct StatusRow: View {
    let mode: AgentMode
    let block: Bool
    let plugin: Bool
    let busy: Bool

    private var lines: (icon: String, color: Color, text: String, note: String?) {
        let note: String? = mode == .guide ? L("status.guide.either") : mode == .wrap ? L("status.wrap.note") : nil
        if mode == .off { return ("info.circle", .secondary, L("status.off"), block || plugin ? L("status.off.leftover") : nil) }
        if mode.ready(block: block, plugin: plugin) { return ("checkmark.seal.fill", .green, L("status.ready"), note) }
        return ("exclamationmark.triangle.fill", .orange, mode == .guide ? L("status.guide.missing") : L("status.hooks.missing"), note)
    }

    var body: some View {
        let s = lines
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if busy { ProgressView().controlSize(.small).frame(width: 20) } else {
                Image(systemName: s.icon).foregroundStyle(s.color).frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(s.text).fontWeight(.medium)
                if let n = s.note { Text(n).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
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
