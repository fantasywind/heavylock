// A short label for a command line: the tool plus its subcommand ("pnpm test", "git push").
// SPDX-License-Identifier: MIT
import Foundation

public enum CommandLabel {
    private static let launchers: Set<String> = ["npx", "bunx", "env", "time", "nice", "caffeinate", "command", "exec"]
    private static let shells: Set<String> = ["bash", "sh", "zsh", "dash", "ksh"]
    private static let interpreters: Set<String> = ["node", "bash", "sh", "zsh", "ruby", "deno", "bun", "python", "python3"]
    private static let valueFlags: Set<String> = ["--filter", "-F", "-C", "--dir", "--cwd", "--prefix", "--workspace", "-w", "-u"]
    /// parts of a `-c` script that only prepare the real command
    private static let preparations: Set<String> = ["cd", "export", "set", "source", "true"]
    private static let assignment = #"^[A-Za-z_][A-Za-z0-9_]*="#

    /// Launchers (fnm exec, npx, pnpm exec, env, time ...) and environment assignments are removed; for
    /// `<shell> -c <script>` the label is that of the first part of the script that does something.
    public static func make(_ cmd: String) -> String { make(cmd, depth: 0) }

    private static func base(_ s: String) -> String { (s as NSString).lastPathComponent }
    private static func isFlag(_ s: String) -> Bool { s.hasPrefix("-") }

    private static func dropFlags(_ tokens: [String]) -> [String] {
        var out = tokens
        while let flag = out.first, isFlag(flag) {
            out.removeFirst()
            if valueFlags.contains(flag), !out.isEmpty { out.removeFirst() }
        }
        return out
    }

    private static func dropAssignments(_ tokens: [String]) -> [String] {
        Array(tokens.drop { $0.range(of: assignment, options: .regularExpression) != nil })
    }

    /// The script after `-c` (also `-lc`, `-l -c` ...), nil when the shell runs a file instead.
    private static func script(_ arguments: [String]) -> String? {
        for (i, a) in arguments.enumerated() {
            guard isFlag(a) else { return nil }
            if !a.hasPrefix("--"), a.hasSuffix("c") { return arguments.dropFirst(i + 1).joined(separator: " ") }
        }
        return nil
    }

    /// The first part of a script that is not mere preparation. Quotes are already gone, so this is a best effort.
    private static func firstCommand(_ script: String) -> String? {
        script.replacingOccurrences(of: #"&&|\|\||[;|\n]"#, with: "\n", options: .regularExpression)
            .split(separator: "\n")
            .map { $0.split(separator: " ").map(String.init) }
            .first { part in
                guard let head = dropAssignments(part).first else { return false }
                return !preparations.contains(head)
            }?
            .joined(separator: " ")
    }

    private static func make(_ cmd: String, depth: Int) -> String {
        var t = dropAssignments(cmd.split(separator: " ").map(String.init))
        var again = true
        while again {
            again = false
            t = dropAssignments(t)
            guard let f = t.first else { break }
            let b = base(f)
            if b == "fnm", t.dropFirst().first == "exec" {
                t = dropFlags(Array(t.dropFirst(2))); again = true
            } else if launchers.contains(b) {
                t = dropFlags(Array(t.dropFirst())); again = true
            } else if ["pnpm", "npm", "yarn"].contains(b) {
                let rest = dropFlags(Array(t.dropFirst()))
                if let sub = rest.first, sub == "exec" || sub == "dlx" { t = dropFlags(Array(rest.dropFirst())); again = true }
            }
        }
        guard let first = t.first else { return cmd.isEmpty ? "?" : String(cmd.prefix(28)) }
        let tool = base(first)
        if shells.contains(tool), let body = script(Array(t.dropFirst())) {
            guard depth < 3, let inner = firstCommand(body) else { return tool }
            return make(inner, depth: depth + 1)
        }
        let rest = ["pnpm", "npm", "yarn"].contains(tool) ? dropFlags(Array(t.dropFirst())) : Array(t.dropFirst())
        let label: String
        if interpreters.contains(tool) || tool.hasPrefix("python") {
            let file = rest.first { !isFlag($0) && ($0.contains("/") || $0.contains(".")) }
            label = file.map { "\(tool) \(base($0))" } ?? tool
        } else if let sub = rest.first, sub.range(of: #"^[A-Za-z][A-Za-z0-9:_-]*$"#, options: .regularExpression) != nil {
            label = "\(tool) \(sub)"
        } else {
            label = tool
        }
        return label.count > 28 ? String(label.prefix(27)) + "…" : label
    }
}
