// Hides likely secrets in command lines. bin/heavy has the same rules in Perl for what it stores and prints; both are
// tested with app/Tests/Fixtures/redaction-cases.tsv, so change them together. Nothing is guessed from randomness:
// a secret without a telling name and without a known format stays visible.
// SPDX-License-Identifier: MIT
import Foundation

public enum Redactor {
    public static let mark = "•••"

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

    /// what a text has to contain for any rule to apply: most commands skip the rules entirely
    private static let hint = regex(#"(?i)token|secret|pass|pwd|credential|cookie|auth|signature|key|sig=|dsn|database|://|bearer|basic|gh[pousr]_|github_pat|sk-[A-Za-z0-9_-]{8}|sk_|rk_|whsec_|hf_|ya29|sg\.|dop_v1|hv[sbr]\.|xox[a-z]-|akia|aiza|npm_[A-Za-z0-9]{16}|glpat-|eyj|-----begin|curl|mysql|mariadb|redis-cli|vault"#)

    // names that only look secret, and endings that say the value is a path or a setting about one
    private static let harmlessPrefix = regex("(?i)^no[-_]|[-_](?:file|path|dir|type|method|mode|provider|stdin|limit|count|ttl|timeout|length|sock)$")
    // Endings that name something else than a secret. Only for options and JSON fields: a variable is hidden. When
    // in doubt a name is left out (PRIMARY_KEY and HASH_KEY are secrets somewhere).
    private static let harmlessEndings = regex("(?i)(?:^|[-_.])(?:(?:cache|sort|foreign|partition|public|routing|row|range|unique|index|shard|idempotency|object|dedup|project)[-_]?keys?|(?:one|two|single|multi|first|second)[-_]?pass)$")
    private static let askPrefix = regex("(?i)^ask[-_]")
    /// what makes the rest of such a name secret after all, besides the secret words
    private static let secretKinds = regex("(?i)(?:^|[-_.])(?:api|access|private|master|signing|encrypt|encryption|hmac)(?:$|[-_.])|encryption|signing")
    private static let harmlessWords = regex("(?i)(?:max|min|num|total|thinking|budget|output|input|prompt|completion)[-_]?tokens|tokenizers?|author(?!iz)")
    private static let secretWords = regex("(?i)token|secret|passw(?:or)?d|passphrase|credential|cookie|api[-_]?key|access[-_]?key|private[-_]?key|auth|database[-_]?url|dsn|(?:^|[-_.])(?:key|pass|pwd)$")
    /// signingKey, dbPass
    private static let camelEndings = regex("[a-z0-9](?:Key|Pass)$")
    /// signing_key_v2, db-pass-2
    private static let innerEndings = regex("(?i)[-_](?:key|pwd|pass)(?![A-Za-z])")
    /// the value of a password option may start with a dash
    private static let passwordWords = regex("(?i)passw(?:or)?d|passphrase")

    private static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Whether the value of the option or variable `name` is a secret.
    static func isSecret(_ name: String, variable: Bool) -> Bool {
        if matches(harmlessPrefix, name) { return false }
        if !variable {
            if matches(askPrefix, name) { return false }
            // the harmless ending goes, what is left of the name still counts
            let range = NSRange(name.startIndex..., in: name)
            if let ending = harmlessEndings.firstMatch(in: name, range: range) {
                let left = (name as NSString).substring(to: ending.range.location)
                return matches(secretWords, left) || matches(secretKinds, left)
            }
        }
        let rest = harmlessWords.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name), withTemplate: "")
        return matches(secretWords, rest) || matches(camelEndings, name) || matches(innerEndings, name)
    }

    /// `PWD=/srv/app` and `--pwd ./x` name a directory, not a password.
    private static func isDirectory(_ name: String, _ value: String) -> Bool {
        name.lowercased() == "pwd" && matches(pathValue, value)
    }
    private static let pathValue = regex(#"^["']?[/~.$]"#)

    private static let headerNames = "(?:proxy-)?authorization|set-cookie|cookie|x-api-key|api-key|x-apikey|apikey|(?:[A-Za-z0-9]+-)+(?:token|secret|auth|api-key|apikey|auth-key|access-key|secret-key)"

    private static let pem = regex(#"-----BEGIN [A-Z0-9 ]*KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*KEY-----|$)"#)
    private static let webhook = regex("(?i)(hooks\\.slack(?:-gov)?\\.com/(?:services|triggers|workflows)/)(?!\(mark))[^\\s\"'?#\\\\]+")
    private static let jsonName = regex(#"(?<!\\)"([A-Za-z0-9_.-]+)"[ \t]*:[ \t]*""#)
    private static let jsonEscapedName = regex(#"\\"([A-Za-z0-9_.-]+)\\"[ \t]*:[ \t]*\\""#)
    private static let header = regex("(?i)(?<![A-Za-z0-9_-])(?:\(headerNames))[\"']?[ \\t]*:[ \\t]*")
    private static let labelled = regex("(?i)(?<![A-Za-z0-9_.-])(?:password|passwd|passphrase)[ \\t]*:[ \\t]+")
    private static let bearer = regex("((?:^|[^A-Za-z0-9_])(?:Bearer|bearer|Basic)[ \\t]+)(?!\(mark))[A-Za-z0-9._~+/=-]{6,}")
    private static let userInfo = regex(#"([A-Za-z][A-Za-z0-9+.-]*://)[^/\s"']+@"#)
    /// a password with blanks in it, not a port number
    private static let spacedUserInfo = regex("([A-Za-z][A-Za-z0-9+.-]*://)(?!\(mark))[^/\\s\"':@]*:(?![0-9]*(?:[/\\s\"']|$))[^/\"'\\n]*@")
    private static let query = regex("(?i)([?&](?:[^=&\\s\"'#]*(?:token|secret|password|passwd|credential|signature|apikey|api[-_]key|access[-_]key|auth)[^=&\\s\"'#]*|key|sig|pwd)=)(?!\(mark))[^&\\s\"'#]+")
    private static let option = regex(#"(?<![A-Za-z0-9_-])--([A-Za-z][A-Za-z0-9_-]*)(=|[ \t]+)"#)
    private static let singleDashNames = "-(?:password|passwd|passphrase|token|secret)|--?(?:src|dest)?(?:store|key)pass"
    private static let singleDash = regex("(?<![A-Za-z0-9_-])(\(singleDashNames))[ \\t]+")
    private static let passSpec = regex(#"(?<![A-Za-z0-9_-])--?pass(?:in|out)?[ \t]+["']?pass:"#)
    private static let settingNames = "[^ \\t\\n]*(?:secret_access_key|session_token|_authToken|_auth|_password|AuthToken|AuthIdent)"
    private static let assignment = regex(#"(?<![A-Za-z0-9_.])([A-Za-z_][A-Za-z0-9_.-]*)="#)
    private static let known = regex(#"\b(?:gh[pousr]_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+|sk-[A-Za-z0-9_-]{8,}|[sr]k_(?:live|test)_[A-Za-z0-9]+|whsec_[A-Za-z0-9+/=]+|hf_[A-Za-z0-9]{16,}|ya29\.[A-Za-z0-9_-]+|SG\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]+|dop_v1_[A-Za-z0-9]+|hv[sbr]\.[A-Za-z0-9_-]{4,}|xox[a-z]-[A-Za-z0-9-]+|AKIA[0-9A-Z]{8,}|AIza[0-9A-Za-z_-]{8,}|npm_[A-Za-z0-9]{16,}|glpat-[A-Za-z0-9_-]+|eyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*){0,2})"#)

    /// only for commands that were already cut short: the cut may have removed what the rules above look for
    private static let cutUserInfo = regex("([A-Za-z][A-Za-z0-9+.-]*://)[^/\\s:@\"']+:(?![0-9]+$)[^/\\s@\"']+$")
    private static let cutKnown = regex(#"\b(?:sk-|[sr]k_(?:live|test)_|whsec_|hf_|ya29\.|SG\.|dop_v1_|hv[sbr]\.|AKIA|AIza|npm_)[A-Za-z0-9_.-]+$"#)

    // what follows a name whose value is secret
    private static let done = regex("^\(mark)(?=$|[\\s\"'&#,\\\\])")
    private static let quoted = regex(#"^(?:"[^"\n]*(?:"|$)|'[^'\n]*(?:'|$))"#)
    /// quoting is lost, so the value may have had blanks: everything up to the next option
    private static let toNextOption = regex(#"^(?:(?!\s+-)[^\n])+"#)
    private static let toDoubleQuote = regex(#"^[^"\n]+"#)
    private static let toSingleQuote = regex(#"^[^'\n]+"#)
    private static let oneWord = regex(#"^[^ \t\n]+"#)
    private static let jsonValue = regex(#"^(?:\\.|[^"\\\n])+"#)
    private static let jsonEscapedValue = regex(#"^(?:(?!\\")[^\n])+"#)
    /// these end where they end: a quote at their start is part of the value
    private static let bounded = [toDoubleQuote, toSingleQuote, jsonValue, jsonEscapedValue]

    /// Flags that carry a secret only for one tool, looked for from its name to the end of that command.
    private struct ToolRule {
        let tool: NSRegularExpression
        /// look only behind the first match of this
        var after: NSRegularExpression? = nil
        let flag: NSRegularExpression
        /// what the value has to look like
        var value: NSRegularExpression? = nil
        var once = false
    }
    private static func toolName(_ name: String) -> NSRegularExpression { regex("(?<![A-Za-z0-9_.-])(?:\(name))(?=[ \\t])") }
    private static let toolRules = [
        ToolRule(tool: toolName("curl"), flag: regex(#"(?<=[ \t])(?:-[A-Za-z#]*?[uU][ \t]*|--(?:proxy-)?user(?:=|[ \t]+))"#),
                 value: regex(#"^(?:"[^"\n]*:|'[^'\n]*:|[^ \t\n"':]*:)"#)),
        ToolRule(tool: toolName("curl"), flag: regex(#"(?<=[ \t])-[A-Za-z#]*?b[ \t]*"#),
                 value: regex(#"^(?:"[^"\n]*=|'[^'\n]*=|[^ \t\n"'=]*=)"#)),
        ToolRule(tool: toolName("mysql[a-z]*|mariadb[a-z-]*"), flag: regex(#"(?<=[ \t])-p(?=[^ \t])"#)),
        ToolRule(tool: toolName("sshpass"), flag: regex(#"(?<=[ \t])-p[ \t]*"#), once: true),
        ToolRule(tool: toolName("redis-cli"), flag: regex(#"(?<=[ \t])-a[ \t]+"#)),
        // which positional argument is the secret depends on which flags take a value: all of them go
        ToolRule(tool: toolName("vault"), after: regex(#"(?<=[ \t])login(?=[ \t])"#),
                 flag: regex(#"(?<=[ \t])(?=[^- \t\n][^= \t\n]*(?:[ \t\n]|$))"#)),
        ToolRule(tool: toolName("config|configure|npm|pnpm|yarn|aws"),
                 after: regex("(?<=[ \\t])set[ \\t]+(?:[^\\n]*?[ \\t])??\(settingNames)(?=[ \\t])"),
                 flag: regex(#"(?<=[ \t])(?=[^- \t\n])"#)),
    ]
    private static let commandEnd = regex(#"[ \t](?:&&|\|\|?|;)[ \t]|\n"#)

    /// Where one rule finds secrets in `text`.
    private static func toolRanges(_ text: String, _ rule: ToolRule) -> [NSRange] {
        let source = text as NSString
        var found: [NSRange] = []
        var done = 0
        for tool in rule.tool.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let start = tool.range.location + tool.range.length
            if start < done { continue }
            let tail = NSRange(location: start, length: source.length - start)
            let end = commandEnd.firstMatch(in: text, range: tail)?.range.location ?? source.length
            var from = start
            if let after = rule.after {
                guard let match = after.firstMatch(in: text, options: .withTransparentBounds,
                                                   range: NSRange(location: start, length: end - start))?.range else { continue }
                from = match.location + match.length
            }
            let segment = source.substring(with: NSRange(location: from, length: end - from))
            found += valueRanges(segment, after: rule.flag, limit: rule.once ? 1 : Int.max) { match, part in
                let value = part.substring(from: match.range.location + match.range.length)
                if let wanted = rule.value, !matches(wanted, value) { return nil }
                return oneWord
            }.map { NSRange(location: from + $0.location, length: $0.length) }
            done = end
        }
        return found
    }

    private static func replace(_ r: NSRegularExpression, _ s: String, _ template: String) -> String {
        r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    /// Hides what follows each match of `prefix` that `value` accepts.
    private static func hideValues(_ text: String, after prefix: NSRegularExpression,
                                   value: (NSTextCheckingResult, NSString) -> NSRegularExpression?) -> String {
        masked(text, valueRanges(text, after: prefix, value: value))
    }

    /// The text with these ranges, which may overlap, replaced by the mark.
    private static func masked(_ text: String, _ ranges: [NSRange]) -> String {
        var merged: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, range.location < NSMaxRange(last) { merged[merged.count - 1] = NSUnionRange(last, range) }
            else { merged.append(range) }
        }
        let out = NSMutableString(string: text)
        for range in merged.reversed() { out.replaceCharacters(in: range, with: mark) }
        return out as String
    }

    /// What follows each match of `prefix` that `value` accepts.
    private static func valueRanges(_ text: String, after prefix: NSRegularExpression, limit: Int = .max,
                                    value: (NSTextCheckingResult, NSString) -> NSRegularExpression?) -> [NSRange] {
        let source = text as NSString
        var ranges: [NSRange] = []
        var copied = 0
        var left = limit
        for match in prefix.matches(in: text, range: NSRange(location: 0, length: source.length)) where left > 0 {
            let start = match.range.location + match.range.length
            guard match.range.location >= copied, start < source.length, let wanted = value(match, source) else { continue }
            let rest = NSRange(location: start, length: source.length - start)
            func first(_ r: NSRegularExpression) -> NSRange? { r.firstMatch(in: text, options: .anchored, range: rest)?.range }
            // hidden already: still the first one, for a limit
            if first(done) != nil { left -= 1; continue }
            // a quote before the header name closes the value; otherwise a quoted value is taken whole
            let found = bounded.contains(where: { $0 === wanted }) ? first(wanted) : first(quoted) ?? first(wanted)
            guard let found, found.length > 0 else { continue }
            ranges.append(NSRange(location: start, length: found.length))
            copied = start + found.length
            left -= 1
        }
        return ranges
    }

    private static func flat(_ text: String) -> String {
        var out = replace(pem, text, mark)
        out = replace(webhook, out, "$1\(mark)")
        for (name, value) in [(jsonName, jsonValue), (jsonEscapedName, jsonEscapedValue)] {
            out = hideValues(out, after: name) { match, source in
                isSecret(source.substring(with: match.range(at: 1)), variable: false) ? value : nil
            }
        }
        for name in [header, labelled] {
            out = hideValues(out, after: name) { match, source in
                let before = match.range.location > 0 ? source.character(at: match.range.location - 1) : 0
                return before == 34 ? toDoubleQuote : before == 39 ? toSingleQuote : toNextOption
            }
        }
        out = replace(bearer, out, "$1\(mark)")
        out = replace(userInfo, out, "$1\(mark)@")
        out = replace(spacedUserInfo, out, "$1\(mark)@")
        out = replace(query, out, "$1\(mark)")
        for names in [option, singleDash] {
            out = hideValues(out, after: names) { match, source in
                let name = source.substring(with: match.range(at: 1))
                if names === option && !isSecret(name, variable: false) { return nil }
                let start = match.range.location + match.range.length
                if isDirectory(name, source.substring(from: start)) { return nil }
                // after a blank, a word starting with "-" is the next option, not a value; a password may be one
                let joined = names === option && source.substring(with: match.range(at: 2)) == "="
                if !joined && source.character(at: start) == 45 && !matches(passwordWords, name) { return nil }
                return toNextOption
            }
        }
        out = hideValues(out, after: passSpec) { _, _ in oneWord }
        // every tool rule sees the same text; what any of them hides is hidden
        out = masked(out, toolRules.flatMap { toolRanges(out, $0) })
        out = hideValues(out, after: assignment) { match, source in
            let name = source.substring(with: match.range(at: 1))
            let value = source.substring(from: match.range.location + match.range.length)
            // "--name=value" is an option; "-DNAME=value" defines a variable
            let at = match.range.location
            let option = at >= 2 && source.substring(with: NSRange(location: at - 2, length: 2)) == "--"
            return isSecret(name, variable: !option) && !isDirectory(name, value) ? toNextOption : nil
        }
        return replace(known, out, mark)
    }

    /// For a command whose quoting is lost. `cut`: the text was truncated before it got here.
    public static func redact(_ text: String, cut: Bool = false) -> (text: String, redacted: Bool) {
        guard matches(hint, text) || cut && (matches(cutUserInfo, text) || matches(cutKnown, text)) else { return (text, false) }
        var out = flat(text)
        if cut {
            out = replace(cutUserInfo, out, "$1\(mark)")
            out = replace(cutKnown, out, mark)
        }
        return (out, out != text)
    }

    private static let wholeOption = regex(#"^--([A-Za-z][A-Za-z0-9_-]*)$"#)
    private static let wholeSingleDash = regex("^(?:\(singleDashNames))$")
    private static let wholePassSpec = regex("^--?pass(?:in|out)?$")
    private static let joinedValue = [
        (regex(#"(?s)^(--([A-Za-z][A-Za-z0-9_-]*)=)(.)"#), false),
        (regex(#"(?s)^(([A-Za-z_][A-Za-z0-9_.-]*)=)(.)"#), true),
    ]
    private static let headerArgument = regex("(?is)^(\\s*(?:\(headerNames))[ \\t]*:[ \\t]*).")
    private static let wholeSettingName = regex("^\(settingNames)$")

    /// What the next argument is, after a flag that announces a secret.
    private enum Pending {
        /// whatever it looks like
        case any
        /// unless it is the next option
        case value
        case directory
        case passSpec
        /// curl: only `user:password` and `name=cookie` hold a secret
        case containing(Character)
    }
    private static let curlUser = regex("^(?:-[A-Za-z#]*[uU]|--(?:proxy-)?user)$")
    private static let curlCookie = regex("^-[A-Za-z#]*b$")
    private static let curlJoined = regex(#"(?s)^(-[A-Za-z#]*?[uU]|--(?:proxy-)?user=)(?=[^ \t]*:)."#)
    private static let curlCookieJoined = regex(#"(?s)^(-[A-Za-z#]*?b)(?=[^ \t]*=)."#)
    private static let mysqlName = regex("^(?:mysql[a-z]*|mariadb[a-z-]*)$")

    /// Text about to be shown that is not a command: a directory, a session name, a project.
    public static func shown(_ text: String?) -> String? { text.map { redact($0).text } }

    /// For a command whose arguments are still apart: exactly the secret argument goes. Returns them joined.
    /// Every rule that applies is asked, and what any of them calls secret is hidden.
    public static func redact(arguments: [String]) -> String {
        var pending: [Pending] = []
        // every tool named so far
        var tools = Set<String>()
        // "vault" … "login", and "config" … "set" … <secret setting>
        var login = 0, setting = 0
        return arguments.map { argument -> String in
            let source = argument as NSString
            let whole = NSRange(location: 0, length: source.length)
            // how much of the argument may stay in front of the mark
            var kept: Int?
            func hide(after length: Int) { kept = min(kept ?? length, length) }
            var next: [Pending] = []

            for wanted in pending {
                switch wanted {
                case .any: hide(after: 0)
                case .value: if !argument.hasPrefix("--") { hide(after: 0) }
                case .directory: if !argument.hasPrefix("--") && !matches(pathValue, argument) { hide(after: 0) }
                case .passSpec: if argument.hasPrefix("pass:") { hide(after: 5) }
                case .containing(let c): if argument.contains(c) { hide(after: 0) }
                }
            }
            if login == 2 && !argument.hasPrefix("-") && !argument.contains("=") { hide(after: 0) }
            if setting == 3 && !argument.hasPrefix("-") { hide(after: 0) }

            if let m = wholeOption.firstMatch(in: argument, range: whole) {
                let name = source.substring(with: m.range(at: 1))
                if isSecret(name, variable: false) {
                    next.append(name.lowercased() == "pwd" ? .directory : matches(passwordWords, name) ? .any : .value)
                }
            }
            if matches(wholeSingleDash, argument) { next.append(matches(passwordWords, argument) ? .any : .value) }
            if matches(wholePassSpec, argument) { next.append(.passSpec) }

            if tools.contains("curl") {
                if matches(curlUser, argument) { next.append(.containing(":")) }
                if matches(curlCookie, argument) { next.append(.containing("=")) }
                for joined in [curlJoined, curlCookieJoined] {
                    if let m = joined.firstMatch(in: argument, range: whole) { hide(after: m.range(at: 1).length) }
                }
            }
            if tools.contains("mysql") && argument.hasPrefix("-p") && argument.count > 2 { hide(after: 2) }
            // its own -p only: the command it runs may have one too
            if tools.contains("sshpass") && argument.hasPrefix("-p") {
                tools.remove("sshpass")
                if argument == "-p" { next.append(.any) } else { hide(after: 2) }
            }
            if tools.contains("redis-cli") && argument == "-a" { next.append(.any) }

            for (pattern, variable) in joinedValue {
                if let m = pattern.firstMatch(in: argument, range: whole) {
                    let name = source.substring(with: m.range(at: 2))
                    if isSecret(name, variable: variable) && !isDirectory(name, source.substring(from: m.range(at: 3).location)) {
                        hide(after: m.range(at: 1).length)
                    }
                }
            }
            if let m = headerArgument.firstMatch(in: argument, range: whole) { hide(after: m.range(at: 1).length) }

            // names count wherever they stand, also in an argument that is hidden
            if login == 1 && argument == "login" { login = 2 }
            if setting == 2 && matches(wholeSettingName, argument) { setting = 3 }
            if setting == 1 && argument == "set" { setting = 2 }
            let base = source.lastPathComponent
            if ["curl", "sshpass", "redis-cli"].contains(base) { tools.insert(base) } else if matches(mysqlName, base) { tools.insert("mysql") }
            if base == "vault" && login == 0 { login = 1 }
            if ["config", "configure", "npm", "pnpm", "yarn", "aws"].contains(base) && setting == 0 { setting = 1 }

            pending = next
            return kept.map { source.substring(to: $0) + mark } ?? redact(argument).text
        }.joined(separator: " ")
    }
}
