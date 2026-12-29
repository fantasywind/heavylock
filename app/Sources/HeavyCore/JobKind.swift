// What a job is doing: a test run, a build, a lint pass ... told by its command line and, for scripts and other
// commands that do not say, by the programs the sampler saw running under it. Only the kind is kept, never the
// arguments of those programs.
// SPDX-License-Identifier: MIT
import Foundation

public enum JobKind: String, CaseIterable {
    case test, e2e, typecheck, lint, build, install, script, other

    /// Which kind stands for a command that does several things.
    private static let priority: [JobKind] = [.e2e, .test, .build, .typecheck, .lint, .install]
    /// commands can be whole programs: the start says what runs
    private static let readLimit = 2000

    // MARK: Command line

    /// What the text of a command tells.
    struct Reading: Equatable {
        /// named by the command itself: nothing seen while it ran changes it
        var explicit: JobKind?
        /// a guess (a file name, a bare `make`, several things at once): what was seen running wins over it
        var hint: JobKind?
        /// a script or a package script, when nothing else tells more
        var isScript = false
    }

    private static let packageManagers: Set<String> = ["npm", "pnpm", "yarn", "bun"]
    private static let shells: Set<String> = ["bash", "sh", "zsh", "dash", "ksh", "fish"]
    private static let launchers: Set<String> = ["npx", "bunx", "env", "time", "nice", "caffeinate", "command", "exec", "nohup",
                                                 "xcrun", "sudo", "arch", "stdbuf", "heavy", "then", "do", "else", "!", "{"]
    /// parts that only prepare the real command, or print
    private static let preparations: Set<String> = ["cd", "export", "set", "source", ".", "true", "echo", "printf", "sleep", "mkdir",
                                                    "pwd", "wait", "trap", "for", "while", "if", "fi", "done", "}", "exit", "ulimit", "umask"]
    private static let valueFlags: Set<String> = ["--filter", "-F", "-C", "--dir", "--cwd", "--prefix", "--workspace", "-w"]
    private static let scriptSuffixes = [".sh", ".bash", ".zsh", ".py", ".js", ".mjs", ".cjs", ".ts", ".mts", ".rb", ".pl", ".swift"]

    private static func base(_ word: Substring) -> String {
        word.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(word[word.utf8.index(after: $0)...]) } ?? String(word)
    }

    private static func isAssignment(_ word: Substring) -> Bool {
        guard let equals = word.utf8.firstIndex(of: UInt8(ascii: "=")), equals != word.startIndex, let first = word.first,
              first.isLetter || first == "_" else { return false }
        return word[..<equals].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// The parts of a command line: what `&&`, `;`, `|` and new lines separate. Quoting is lost, so this is a best effort.
    /// Goes by bytes: a long range reads tens of thousands of commands, and characters cost several times as much.
    private static func parts(_ command: String) -> [[Substring]] {
        let text = command.utf8.count > readLimit ? command.prefix(readLimit) : command[...]
        var out: [[Substring]] = [], words: [Substring] = []
        var start: String.Index?
        func word(to end: String.Index) {
            guard let from = start else { return }
            start = nil
            var bytes = text.utf8[from..<end]
            while let c = bytes.first, c == 0x22 || c == 0x27 || c == 0x28 { bytes = bytes.dropFirst() }   // " ' (
            while let c = bytes.last, c == 0x22 || c == 0x27 || c == 0x29 { bytes = bytes.dropLast() }     // " ' )
            if !bytes.isEmpty { words.append(Substring(bytes)) }
        }
        var i = text.startIndex
        for byte in text.utf8 {
            switch byte {
            case 0x20, 0x09: word(to: i)
            case 0x26, 0x3B, 0x7C, 0x0A...0x0D:   // & ; | and new lines
                word(to: i)
                if !words.isEmpty { out.append(words); words = [] }
            default: if start == nil { start = i }
            }
            i = text.utf8.index(after: i)
        }
        word(to: text.endIndex)
        if !words.isEmpty { out.append(words) }
        return out
    }

    private static let meanings: [String: JobKind] = [
        "e2e": .e2e, "playwright": .e2e, "cypress": .e2e,
        "test": .test, "tests": .test, "spec": .test, "jest": .test, "vitest": .test, "pytest": .test, "uat": .test,
        "typecheck": .typecheck, "tsc": .typecheck,
        "lint": .lint, "eslint": .lint, "format": .lint, "prettier": .lint,
        "build": .build, "compile": .build, "install": .install,
    ]
    /// Which word of a name wins.
    private static let namedOrder: [JobKind] = [.e2e, .test, .typecheck, .lint, .build, .install]

    /// Every name of an e2e run has a `2` or a `y`: most arguments need no closer look.
    private static func mayNameE2E(_ word: Substring) -> Bool {
        for byte in word.utf8 where byte == 0x32 || byte == 0x79 || byte == 0x59 { return true }
        return false
    }

    /// The kind a script name or file name suggests.
    static func named(_ name: String) -> JobKind? {
        var best = namedOrder.count
        var type = false, check = false
        func word(_ bytes: Substring.UTF8View) {
            guard bytes.count >= 3, bytes.count <= 10 else { return }
            let word = String(Substring(bytes))
            if let kind = meanings[word], let order = namedOrder.firstIndex(of: kind) { best = min(best, order) }
            if word == "type" { type = true } else if word == "check" { check = true }
        }
        let bytes = name.lowercased()[...].utf8
        var start: String.Index?
        var i = bytes.startIndex
        for byte in bytes {
            // letters and digits; everything beyond ASCII counts as a letter
            let inside = byte >= 0x61 && byte <= 0x7A || byte >= 0x30 && byte <= 0x39 || byte >= 0x80
            if inside { if start == nil { start = i } } else if let from = start { word(bytes[from..<i]); start = nil }
            i = bytes.index(after: i)
        }
        if let from = start { word(bytes[from...]) }
        if type && check { best = min(best, 2) }
        return best < namedOrder.count ? namedOrder[best] : nil
    }

    /// What the program `tool` does with `arguments`, when the two say so.
    private static func program(_ tool: String, _ arguments: ArraySlice<Substring>) -> Reading {
        func explicit(_ kind: JobKind) -> Reading { Reading(explicit: kind) }
        func has(_ any: String...) -> Bool { arguments.contains { any.contains(String($0)) } }
        let words = arguments.filter { !$0.hasPrefix("-") }.map(String.init)
        let first = words.first ?? ""
        switch tool {
        case "jest", "vitest", "pytest", "py.test", "mocha", "ava", "rspec", "phpunit", "tox", "nose2", "ctest", "xctest", "unittest", "swift-test":
            return explicit(.test)
        case "playwright": return explicit(first == "install" || first == "install-deps" ? .install : .e2e)
        case "cypress": return explicit(first == "install" ? .install : .e2e)
        case "wdio", "detox", "maestro": return explicit(.e2e)
        case "tsc", "tsgo", "vue-tsc", "svelte-check", "mypy", "pyright": return explicit(.typecheck)
        case "eslint", "eslint_d", "prettier", "oxlint", "biome", "ruff", "stylelint", "swiftlint", "swiftformat", "shellcheck", "rubocop",
             "golangci-lint", "ktlint", "commitlint":
            return explicit(.lint)
        case "webpack", "rollup", "tsup", "rsbuild", "rspack", "swift-build": return explicit(.build)
        case "rustc", "swiftc", "swift-frontend", "clang", "clang++", "gcc", "g++", "javac", "ld", "esbuild", "swc", "cmake", "ninja":
            return Reading(hint: .build)
        case "vite", "next", "nuxt", "astro", "remix":
            return first == "build" ? explicit(.build) : first == "lint" ? explicit(.lint) : Reading()
        case "xcodebuild":
            if has("test", "test-without-building") { return explicit(.test) }
            return has("-list", "-version", "-showBuildSettings", "-showsdks") ? Reading() : explicit(.build)
        case "swift":
            switch first {
            case "test": return explicit(.test)
            case "build", "run": return explicit(.build)
            case "package": return has("resolve", "update") ? explicit(.install) : Reading()
            default: return first.hasSuffix(".swift") ? Reading(hint: named(first), isScript: true) : Reading()
            }
        case "cargo":
            switch first {
            case "test", "nextest", "bench": return explicit(.test)
            case "build", "b", "doc": return explicit(.build)
            case "check": return explicit(.typecheck)
            case "clippy", "fmt": return explicit(.lint)
            case "install", "fetch": return explicit(.install)
            default: return Reading()
            }
        case "go":
            switch first {
            case "test": return explicit(.test)
            case "build": return explicit(.build)
            case "vet", "fmt": return explicit(.lint)
            case "mod", "install", "get": return explicit(.install)
            default: return Reading()
            }
        case "deno":
            switch first {
            case "test": return explicit(.test)
            case "lint", "fmt": return explicit(.lint)
            case "check": return explicit(.typecheck)
            default: return Reading(isScript: true)
            }
        case "docker", "podman": return words.prefix(3).contains("build") ? explicit(.build) : Reading()
        case "pip", "pip3", "pipenv", "poetry", "brew", "pod", "gem", "bundle", "apt", "apt-get", "composer", "uv":
            return words.prefix(2).contains { ["install", "sync", "add"].contains($0) } ? explicit(.install) : Reading()
        case "make", "gmake", "gradle", "gradlew", "mvn", "mvnw", "bazel", "just":
            if let kind = words.compactMap({ named($0) }).min(by: { rank($0) < rank($1) }) { return explicit(kind) }
            return Reading(hint: .build)
        case "nx", "turbo":
            var targets = words
            for (i, word) in arguments.enumerated() where word.hasPrefix("--target") {
                targets.append(word.contains("=") ? String(word.drop { $0 != "=" }.dropFirst())
                               : arguments.dropFirst(i + 1).first.map(String.init) ?? "")
            }
            if let kind = targets.compactMap({ named($0) }).min(by: { rank($0) < rank($1) }) { return explicit(kind) }
            return Reading(isScript: true)
        default: return Reading()
        }
    }

    private static func rank(_ kind: JobKind) -> Int { priority.firstIndex(of: kind) ?? priority.count }

    private static func packageCommand(_ tool: String, _ arguments: ArraySlice<Substring>) -> Reading {
        var rest = arguments
        var recursiveTarget = false
        while let flag = rest.first, flag.hasPrefix("-") {
            if flag == "-r" || flag == "--recursive" { recursiveTarget = true }
            rest = rest.dropFirst(valueFlags.contains(String(flag)) ? 2 : 1)
        }
        guard let sub = rest.first.map(String.init) else {
            // bare `yarn` installs
            return tool == "yarn" && !recursiveTarget ? Reading(explicit: .install) : Reading()
        }
        let after = rest.dropFirst()
        switch sub {
        case "install", "i", "ci", "add", "update", "up", "rebuild", "dedupe", "remove": return Reading(explicit: .install)
        case "exec", "dlx", "x": return reading(part: Array(after.drop { $0.hasPrefix("-") }))
        case "run", "run-script":
            return packageCommand(tool, after)
        case "workspace" where tool == "yarn" && after.count > 1: return packageCommand(tool, after.dropFirst())
        case "test", "t": return Reading(explicit: arguments.contains(where: mayNameE2E) && named(arguments.joined(separator: " ")) == .e2e ? .e2e : .test)
        default:
            if let kind = named(sub) { return Reading(explicit: kind) }
            // a package's own tool run without `exec`
            let direct = program(sub, after)
            return direct == Reading() ? Reading(isScript: true) : direct
        }
    }

    /// `node …/node_modules/.bin/tsc`, `node …/node_modules/jest/bin/jest.js`: the tool is the file or its package.
    private static func javaScript(_ arguments: ArraySlice<Substring>) -> Reading {
        if arguments.contains("--test") { return Reading(explicit: .test) }
        var rest = arguments
        while let flag = rest.first, flag.hasPrefix("-") {
            if flag == "-e" || flag == "-p" || flag == "--eval" || flag == "--print" { return Reading(isScript: true) }
            rest = rest.dropFirst(["-r", "--require", "--import", "--loader"].contains(String(flag)) ? 2 : 1)
        }
        guard let file = rest.first else { return Reading() }
        var name = base(file)
        for suffix in [".js", ".mjs", ".cjs", ".ts"] where name.hasSuffix(suffix) { name = String(name.dropLast(suffix.count)); break }
        if let modules = file.range(of: "node_modules/", options: .backwards) {
            let path = file[modules.upperBound...].split(separator: "/")
            var package = path.first.map(String.init) ?? ""
            if package == ".bin" || package == ".pnpm" { package = name }
            if package == "typescript" { package = name }
            if package.hasPrefix("@"), path.count > 1 { package = String(path[1]) }
            for tool in [name, package] {
                let found = ["npm", "pnpm", "yarn"].contains(tool) ? packageCommand(tool, rest.dropFirst()) : program(tool, rest.dropFirst())
                if found.explicit != nil || found.hint != nil { return found }
            }
            return Reading(isScript: true)
        }
        if ["npm", "npm-cli", "pnpm", "yarn"].contains(name) { return packageCommand(name == "npm-cli" ? "npm" : name, rest.dropFirst()) }
        return Reading(hint: named(base(file)), isScript: true)
    }

    private static func python(_ arguments: ArraySlice<Substring>) -> Reading {
        var rest = arguments
        while let flag = rest.first, flag.hasPrefix("-") {
            if flag == "-c" || flag == "-" { return Reading(isScript: true) }
            if flag == "-m" {
                let module = rest.dropFirst()
                guard let name = module.first else { return Reading(isScript: true) }
                let found = program(String(name), module.dropFirst())
                return found == Reading() ? Reading(isScript: true) : found
            }
            rest = rest.dropFirst()
        }
        guard let file = rest.first else { return Reading(isScript: true) }
        if base(file) == "manage.py" && rest.dropFirst().first == "test" { return Reading(explicit: .test) }
        return Reading(hint: named(base(file)), isScript: true)
    }

    /// flags of a launcher that take the next word
    private static let launcherValueFlags: [String: Set<String>] = [
        "nice": ["-n"], "env": ["-u", "-C"], "sudo": ["-u", "-g"], "timeout": ["-k", "-s"], "gtimeout": ["-k", "-s"],
        "caffeinate": ["-t", "-w"], "xcrun": ["--sdk", "-sdk", "--toolchain"], "npx": ["-p", "--package"], "time": ["-o"],
    ]

    private static func afterFlags(_ tool: String, _ words: ArraySlice<Substring>) -> ArraySlice<Substring> {
        var rest = words
        while let flag = rest.first, flag.hasPrefix("-") {
            rest = rest.dropFirst(launcherValueFlags[tool]?.contains(String(flag)) == true ? 2 : 1)
        }
        return rest
    }

    /// One part of a command line.
    private static func reading(part words: [Substring]) -> Reading {
        var rest = words[...]
        var inShell = false
        while let word = rest.first {
            if isAssignment(word) { rest = rest.dropFirst(); continue }
            let tool = base(word)
            if packageManagers.contains(tool) { break }
            if tool == "fnm" && rest.dropFirst().first == "exec" {
                rest = rest.dropFirst(2).drop { $0.hasPrefix("-") }
            } else if tool == "timeout" || tool == "gtimeout" {
                rest = afterFlags(tool, rest.dropFirst()).dropFirst()
            } else if launchers.contains(tool) {
                rest = afterFlags(tool, rest.dropFirst())
            } else if (tool == "uv" || tool == "poetry" || tool == "bundle") && (rest.dropFirst().first == "run" || rest.dropFirst().first == "exec") {
                rest = rest.dropFirst(2).drop { $0.hasPrefix("-") }
            } else if shells.contains(tool) {
                inShell = true
                var arguments = rest.dropFirst()
                var script = false
                while let flag = arguments.first, flag.hasPrefix("-") {
                    if !flag.hasPrefix("--") && flag.hasSuffix("c") { script = true }
                    arguments = arguments.dropFirst()
                }
                if !script {
                    guard let file = arguments.first else { return Reading(isScript: true) }
                    return Reading(hint: named(base(file)), isScript: true)
                }
                rest = arguments
            } else {
                break
            }
        }
        guard let word = rest.first else { return Reading(isScript: inShell) }
        var tool = base(word)
        let arguments = rest.dropFirst()
        var out: Reading
        if packageManagers.contains(tool) {
            out = tool == "bun" && arguments.first == "test" ? Reading(explicit: .test) : packageCommand(tool, arguments)
        } else if tool == "node" || tool == "tsx" || tool == "ts-node" {
            out = javaScript(arguments)
        } else if tool.lowercased().hasPrefix("python") {
            out = python(arguments)
        } else {
            if tool.hasSuffix(".js") { tool = String(tool.dropLast(3)) }
            out = program(tool, arguments)
            if out == Reading() {
                if preparations.contains(tool) {
                    out = Reading()
                } else if tool == "ruby" || tool == "perl" || scriptSuffixes.contains(where: tool.hasSuffix) {
                    let file = scriptSuffixes.contains(where: tool.hasSuffix) ? tool : arguments.first { !$0.hasPrefix("-") }.map(base) ?? ""
                    out = Reading(hint: named(file), isScript: true)
                }
            }
        }
        if inShell && out.explicit == nil && out.hint == nil { out.isScript = true }
        return out
    }

    static func read(_ command: String) -> Reading {
        var explicit: [JobKind] = [], hints: [JobKind] = []
        var script = false
        let all = parts(command)
        if all.count == 1 { return reading(part: all[0]) }
        for words in all {
            let r = reading(part: words)
            if let kind = r.explicit { explicit.append(kind) }
            if let kind = r.hint { hints.append(kind) }
            script = script || r.isScript
            // what follows the code of `python -c` is that code, not commands
            if r.isScript, words.contains("-c") || words.contains("-e"),
               let tool = words.first(where: { !isAssignment($0) }).map(base), tool == "node" || tool.lowercased().hasPrefix("python") { break }
        }
        func best(_ kinds: [JobKind]) -> JobKind? { kinds.min { rank($0) < rank($1) } }
        if Set(explicit).count > 1 { return Reading(hint: best(explicit), isScript: script) }
        return Reading(explicit: explicit.first, hint: best(hints), isScript: script)
    }

    // MARK: A process

    /// What a running program says about the job, `strong` when it says what everything it starts is for. Package
    /// managers only count when they install, shells and unknown programs not at all.
    static func process(_ argv: [String]) -> (kind: JobKind, strong: Bool)? {
        guard let first = argv.first else { return nil }
        // vitest renames its processes to "node (vitest 1)"
        if first.contains("(vitest") { return (.test, true) }
        let words = argv.prefix(64).map { Substring($0.prefix(512)) }
        let tool = base(words[0])
        if shells.contains(tool) || tool.hasPrefix("-") { return nil }
        let arguments = words.dropFirst()
        let found: Reading
        if tool == "node" || tool == "bun" || tool == "tsx" || tool == "ts-node" {
            found = tool == "bun" && arguments.first == "test" ? Reading(explicit: .test) : javaScript(arguments)
        } else if tool.lowercased().hasPrefix("python") {
            found = python(arguments)
        } else if ["npm", "pnpm", "yarn"].contains(tool) {
            found = packageCommand(tool, arguments)
        } else {
            found = program(tool, arguments)
        }
        // a package script says nothing by its name here: what it starts does
        let manager = ["npm", "pnpm", "yarn"].contains(tool)
            || arguments.first.map { ["npm", "npm-cli.js", "pnpm", "pnpm.cjs", "pnpm.js", "yarn", "yarn.js"].contains(base($0)) } == true
        if manager { return found.explicit == .install ? (.install, true) : nil }
        if ["make", "gmake", "nx", "turbo", "just"].contains(tool) { return found.explicit != nil || found.hint != nil ? (.build, false) : nil }
        if let kind = found.explicit { return (kind, true) }
        // compilers: test runs and type checks start them too
        if let kind = found.hint, !found.isScript { return (kind, false) }
        return nil
    }

    // MARK: Both together

    /// CPU seconds seen per kind, as `tasks.kind_cpu` holds them: "build:1.5,test:20".
    static func decode(_ text: String?) -> [JobKind: Double] {
        var out: [JobKind: Double] = [:]
        for pair in (text ?? "").split(separator: ",") {
            let sides = pair.split(separator: ":")
            if sides.count == 2, let kind = JobKind(rawValue: String(sides[0])), let seconds = Double(sides[1]) { out[kind] = seconds }
        }
        return out
    }

    static func encode(_ seconds: [JobKind: Double]) -> String {
        seconds.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key.rawValue):\((($0.value * 100).rounded()) / 100)" }
            .joined(separator: ",")
    }

    /// less CPU time than this is a passing helper, not what the job is for
    private static let minObserved = 0.2

    static func observed(_ text: String?) -> JobKind? {
        guard let text, !text.isEmpty else { return nil }
        return decode(text).filter { $0.value >= minObserved }
            .min { $0.value != $1.value ? $0.value > $1.value : rank($0.key) < rank($1.key) }?.key
    }
}

/// `kind <kind> <regex>` lines of the rules file (`include` and `exclude` there are the gate's).
public struct KindRules {
    /// A pattern can take forever on some text (`(a+)+$`): each gets this many seconds of one query, then it is ignored.
    static let budget = 0.5

    private final class Rule {
        let kind: JobKind
        private let regex: NSRegularExpression
        private var left = KindRules.budget

        init(_ kind: JobKind, _ regex: NSRegularExpression) { self.kind = kind; self.regex = regex }

        func matches(_ text: String, _ range: NSRange) -> Bool {
            guard left > 0 else { return false }
            let started = DispatchTime.now().uptimeNanoseconds
            func spent() -> Double { Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9 }
            var found = false
            // with `reportProgress` the block is also called, without a result, while a match takes long
            regex.enumerateMatches(in: text, options: .reportProgress, range: range) { result, _, stop in
                found = result != nil
                if found || spent() > left { stop.pointee = true }
            }
            left -= spent()
            return found
        }
    }

    private let rules: [Rule]

    public init(_ text: String) {
        rules = text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, fields[0] == "kind", let kind = JobKind(rawValue: String(fields[1])),
                  let regex = try? NSRegularExpression(pattern: String(fields[2])) else { return nil }
            return Rule(kind, regex)
        }
    }

    public static func load(_ config: HeavyConfig) -> KindRules {
        KindRules((try? String(contentsOfFile: config.values["RULES"] ?? home + "/.config/heavylock/rules", encoding: .utf8)) ?? "")
    }

    func match(_ command: String) -> JobKind? {
        guard !rules.isEmpty else { return nil }
        let range = NSRange(command.startIndex..., in: command)
        return rules.first { $0.matches(command, range) }?.kind
    }
}

/// The kind of each job of one query. Commands repeat, so each is read once.
final class Classifier {
    private let rules: KindRules
    private var memo: [String: (rule: JobKind?, reading: JobKind.Reading)] = [:]

    init(_ rules: KindRules) { self.rules = rules }

    func kind(_ command: String, observed: String?) -> JobKind {
        let known = memo[command] ?? {
            let value = (rule: rules.match(command), reading: JobKind.read(command))
            memo[command] = value
            return value
        }()
        return known.rule ?? known.reading.explicit ?? JobKind.observed(observed) ?? known.reading.hint
            ?? (known.reading.isScript ? .script : .other)
    }
}
