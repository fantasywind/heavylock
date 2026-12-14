// Installs and inspects the pieces HeavyLock connects: the `heavy` command, the Claude Code plugin,
// the managed CLAUDE.md block and launch at login. Every change is made only from an explicit button.
// SPDX-License-Identifier: MIT
import HeavyCore
import AppKit
import Foundation
import ServiceManagement

enum Integration {
    static let marketplace = "fantasywind/heavylock"
    static let pluginID = "heavylock@heavylock"
    static let cliLink = home + "/.local/bin/heavy"
    static let claudeMD = home + "/.claude/CLAUDE.md"
    static let blockBegin = "<!-- heavylock:begin"
    static let blockEnd = "<!-- heavylock:end -->"
    /// share/claude-md-block.md, copied into the bundle (the same file install.sh uses)
    static var block: String {
        Bundle.main.path(forResource: "claude-md-block", ofType: "md").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// The `heavy` script shipped inside the app bundle.
    static var bundledCLI: String? { Bundle.main.path(forResource: "heavy", ofType: nil, inDirectory: "bin") }

    // MARK: command line

    enum CLIState { case linked, otherInstall(String), missing }

    static var cliState: CLIState {
        let fm = FileManager.default
        if let dest = try? fm.destinationOfSymbolicLink(atPath: cliLink) {
            return dest == bundledCLI ? .linked : .otherInstall(dest)
        }
        if fm.fileExists(atPath: cliLink) { return .otherInstall(cliLink) }
        if let found = shell("command -v heavy").output.split(separator: "\n").first, !found.isEmpty { return .otherInstall(String(found)) }
        return .missing
    }

    static func linkCLI() throws {
        guard let src = bundledCLI else { throw message(L("This build does not include the heavy command.")) }
        let fm = FileManager.default
        try fm.createDirectory(atPath: (cliLink as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if (try? fm.destinationOfSymbolicLink(atPath: cliLink)) != nil { try fm.removeItem(atPath: cliLink) }
        guard !fm.fileExists(atPath: cliLink) else { throw message(LF("%@ already exists and is not a link; remove it first.", cliLink)) }
        try fm.createSymbolicLink(atPath: cliLink, withDestinationPath: src)
    }

    // MARK: Claude Code plugin

    static var claudeAvailable: Bool { shell("command -v claude").status == 0 }

    static var pluginInstalled: Bool {
        guard let data = FileManager.default.contents(atPath: home + "/.claude/plugins/installed_plugins.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let plugins = obj["plugins"] as? [String: Any] else { return false }
        return plugins[pluginID] != nil
    }

    static func installPlugin() -> (ok: Bool, output: String) {
        let r = shell("claude plugin marketplace add \(marketplace) && claude plugin install \(pluginID)")
        return (r.status == 0, r.output)
    }

    static func uninstallPlugin() -> (ok: Bool, output: String) {
        let r = shell("claude plugin uninstall \(pluginID)")
        return (r.status == 0, r.output)
    }

    // MARK: CLAUDE.md block

    static var blockInstalled: Bool {
        ((try? String(contentsOfFile: claudeMD, encoding: .utf8)) ?? "").contains(blockBegin)
    }

    static func setBlock(_ on: Bool) throws {
        let fm = FileManager.default
        var text = (try? String(contentsOfFile: claudeMD, encoding: .utf8)) ?? ""
        if let start = text.range(of: blockBegin), let end = text.range(of: blockEnd, range: start.upperBound..<text.endIndex) {
            var lower = start.lowerBound
            var upper = end.upperBound
            if lower > text.startIndex, text[text.index(before: lower)] == "\n" { lower = text.index(before: lower) }
            if upper < text.endIndex, text[upper] == "\n" { upper = text.index(after: upper) }
            text.removeSubrange(lower..<upper)
        }
        if on {
            guard !block.isEmpty else { throw message(L("This build does not include the CLAUDE.md block.")) }
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            text += (text.isEmpty ? "" : "\n") + block + "\n"
        }
        try fm.createDirectory(atPath: (claudeMD as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: claudeMD, atomically: true, encoding: .utf8)
    }

    // MARK: launch at login

    static var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    static func setLaunchAtLogin(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }

    // MARK: helpers

    struct Failure: LocalizedError { let errorDescription: String? }
    static func message(_ s: String) -> Failure { Failure(errorDescription: s) }

    /// Run a command in the user's login shell, so PATH matches their terminal (GUI apps get a minimal PATH).
    @discardableResult
    static func shell(_ command: String) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        p.arguments = ["-lc", command]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
