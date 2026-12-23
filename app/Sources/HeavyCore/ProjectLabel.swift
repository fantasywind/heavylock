// Project label of a working directory, shared by the sampler and the queries.
// SPDX-License-Identifier: MIT
import Foundation

public enum ProjectLabel {
    /// Claude Code background jobs run in ~/.claude/jobs/<id>; their state.json carries a readable name.
    private static func jobName(_ id: String) -> String? {
        guard let data = FileManager.default.contents(atPath: home + "/.claude/jobs/\(id)/state.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = obj["name"] as? String, !name.isEmpty else { return nil }
        return name
    }

    /// The git repository name (plus worktree), a Claude Code job name, or the folder name.
    public static func resolve(_ cwd: String) -> String {
        if let g = regexGroups(#"/\.claude/jobs/([0-9a-f]+)"#, cwd), let id = g[1], let name = jobName(id) { return name }
        let fm = FileManager.default
        var dir = cwd
        while dir.count > 1 {
            let dotGit = dir + "/.git"
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                let repo = (dir as NSString).lastPathComponent
                if isDir.boolValue { return repo }
                // worktree: .git is a file "gitdir: <main>/.git/worktrees/<name>"
                if let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
                   let g = regexGroups(#"gitdir:\s*(.+)/\.git/worktrees/([^/\s]+)"#, text), let main = g[1], let wt = g[2] {
                    return "\((main as NSString).lastPathComponent) (\(wt.prefix(14)))"
                }
                return repo
            }
            dir = (dir as NSString).deletingLastPathComponent
        }
        let leaf = (cwd as NSString).lastPathComponent
        return leaf.isEmpty ? cwd : leaf
    }

    /// "repo (worktree)" as stored, split in two
    public static func split(_ label: String) -> (project: String, worktree: String?) {
        guard label.hasSuffix(")"), let open = label.range(of: " (", options: .backwards) else { return (label, nil) }
        return (String(label[..<open.lowerBound]), String(label[open.upperBound..<label.index(before: label.endIndex)]))
    }
}
