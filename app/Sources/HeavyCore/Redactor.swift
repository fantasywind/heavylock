// Hides likely secrets in command lines. bin/heavy has the same rules in Perl for what it stores and prints; both are
// tested with app/Tests/Fixtures/redaction-cases.tsv, so change them together. Nothing is guessed from randomness:
// a secret without a telling name and without a known format stays visible.
// SPDX-License-Identifier: MIT
import Foundation

public enum Redactor {
    public static let mark = "•••"

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

    /// what a text has to contain for any rule to apply: most commands skip the rules entirely
    private static let hint = regex(#"(?i)token|secret|passw|passphrase|credential|cookie|auth|signature|api[-_]?key|access[-_]?key|private[-_]?key|database[-_]?url|dsn|[_-](?:key|pwd|pass)|(?:key|sig|pwd)=|://[^/\n]*@|bearer|basic|gh[pousr]_|github_pat|sk-[A-Za-z0-9_-]{8}|xox[a-z]-|akia|aiza|npm_[A-Za-z0-9]{16}|glpat-|eyj|-----begin"#)

    // names that only look secret, and endings that say the value is a path or a setting about one
    private static let harmlessPrefix = regex("(?i)^no[-_]|[-_](?:file|path|dir|type|method|mode|provider|stdin|limit|count|ttl|timeout|length|sock)$")
    private static let harmlessWords = regex("(?i)(?:max|min|num|total|thinking|budget|output|input|prompt|completion)[-_]?tokens|tokenizers?|author(?!iz)")
    private static let secretWords = regex("(?i)token|secret|passw(?:or)?d|passphrase|credential|cookie|api[-_]?key|access[-_]?key|private[-_]?key|auth|database[-_]?url|dsn")
    private static let variableEndings = regex("(?i)_(?:key|pwd|pass)(?![A-Za-z])")

    private static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Whether the value of the option or variable `name` is a secret.
    static func isSecret(_ name: String, variable: Bool) -> Bool {
        if matches(harmlessPrefix, name) { return false }
        let rest = harmlessWords.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name), withTemplate: "")
        return matches(secretWords, rest) || (variable && matches(variableEndings, name))
    }

    private static let headerNames = "(?:proxy-)?authorization|set-cookie|cookie|x-api-key|api-key|(?:[A-Za-z0-9]+-)+(?:token|secret|auth|api-key|apikey)"

    private static let pem = regex(#"-----BEGIN [A-Z0-9 ]*KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*KEY-----|$)"#)
    private static let header = regex("(?i)(?<![A-Za-z0-9_-])(?:\(headerNames))[\"']?[ \\t]*:[ \\t]*")
    private static let bearer = regex("((?:^|[^A-Za-z0-9_])(?:Bearer|bearer|Basic)[ \\t]+)(?!\(mark))[A-Za-z0-9._~+/=-]{6,}")
    private static let userInfo = regex(#"([A-Za-z][A-Za-z0-9+.-]*://)[^/\s"']+@"#)
    /// a password with blanks in it, not a port number
    private static let spacedUserInfo = regex("([A-Za-z][A-Za-z0-9+.-]*://)(?!\(mark))[^/\\s\"':@]*:(?![0-9]*(?:[/\\s\"']|$))[^/\"'\\n]*@")
    private static let query = regex("(?i)([?&](?:[^=&\\s\"'#]*(?:token|secret|password|passwd|credential|signature|apikey|api[-_]key|access[-_]key|auth)[^=&\\s\"'#]*|key|sig|pwd)=)(?!\(mark))[^&\\s\"'#]+")
    private static let option = regex(#"(?<![A-Za-z0-9_-])--([A-Za-z][A-Za-z0-9_-]*)(=|[ \t]+)"#)
    private static let assignment = regex(#"(?<![A-Za-z0-9_.])([A-Za-z_][A-Za-z0-9_.-]*)="#)
    private static let known = regex(#"\b(?:gh[pousr]_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+|sk-[A-Za-z0-9_-]{8,}|xox[a-z]-[A-Za-z0-9-]+|AKIA[0-9A-Z]{8,}|AIza[0-9A-Za-z_-]{8,}|npm_[A-Za-z0-9]{16,}|glpat-[A-Za-z0-9_-]+|eyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*){0,2})"#)

    /// only for commands that were already cut short: the cut may have removed what the rules above look for
    private static let cutUserInfo = regex("([A-Za-z][A-Za-z0-9+.-]*://)[^/\\s:@\"']+:(?![0-9]+$)[^/\\s@\"']+$")
    private static let cutKnown = regex(#"\b(?:sk-|AKIA|AIza|npm_)[A-Za-z0-9_-]+$"#)

    // what follows a name whose value is secret
    private static let done = regex("^\(mark)(?=$|[\\s\"'&#,])")
    private static let quoted = regex(#"^(?:"[^"\n]*(?:"|$)|'[^'\n]*(?:'|$))"#)
    /// quoting is lost, so the value may have had blanks: everything up to the next option
    private static let toNextOption = regex(#"^(?:(?!\s+-)[^\n])+"#)
    private static let toDoubleQuote = regex(#"^[^"\n]+"#)
    private static let toSingleQuote = regex(#"^[^'\n]+"#)

    private static func replace(_ r: NSRegularExpression, _ s: String, _ template: String) -> String {
        r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    /// Hides what follows each match of `prefix` that `value` accepts.
    private static func hideValues(_ text: String, after prefix: NSRegularExpression,
                                   value: (NSTextCheckingResult, NSString) -> NSRegularExpression?) -> String {
        let source = text as NSString
        var out = ""
        var copied = 0
        for match in prefix.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let start = match.range.location + match.range.length
            guard match.range.location >= copied, start < source.length, let wanted = value(match, source) else { continue }
            let rest = NSRange(location: start, length: source.length - start)
            func first(_ r: NSRegularExpression) -> NSRange? { r.firstMatch(in: text, options: .anchored, range: rest)?.range }
            if first(done) != nil { continue }
            // a quote before the header name closes the value; otherwise a quoted value is taken whole
            let found = wanted === toDoubleQuote || wanted === toSingleQuote ? first(wanted) : first(quoted) ?? first(wanted)
            guard let found, found.length > 0 else { continue }
            out += source.substring(with: NSRange(location: copied, length: start - copied)) + mark
            copied = start + found.length
        }
        return out + source.substring(from: copied)
    }

    private static func flat(_ text: String) -> String {
        var out = replace(pem, text, mark)
        out = hideValues(out, after: header) { match, source in
            let before = match.range.location > 0 ? source.character(at: match.range.location - 1) : 0
            return before == 34 ? toDoubleQuote : before == 39 ? toSingleQuote : toNextOption
        }
        out = replace(bearer, out, "$1\(mark)")
        out = replace(userInfo, out, "$1\(mark)@")
        out = replace(spacedUserInfo, out, "$1\(mark)@")
        out = replace(query, out, "$1\(mark)")
        out = hideValues(out, after: option) { match, source in
            guard isSecret(source.substring(with: match.range(at: 1)), variable: false) else { return nil }
            let start = match.range.location + match.range.length
            // after a blank, a word starting with "-" is the next option, not a value
            if source.substring(with: match.range(at: 2)) != "=" && start < source.length && source.character(at: start) == 45 { return nil }
            return toNextOption
        }
        out = hideValues(out, after: assignment) { match, source in
            isSecret(source.substring(with: match.range(at: 1)), variable: true) ? toNextOption : nil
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
    private static let joinedValue = [
        (regex(#"(?s)^(--([A-Za-z][A-Za-z0-9_-]*)=)."#), false),
        (regex(#"(?s)^(([A-Za-z_][A-Za-z0-9_.-]*)=)."#), true),
    ]
    private static let headerArgument = regex("(?is)^(\\s*(?:\(headerNames))[ \\t]*:[ \\t]*).")

    /// Text about to be shown that is not a command: a directory, a session name, a project.
    public static func shown(_ text: String?) -> String? { text.map { redact($0).text } }

    /// For a command whose arguments are still apart: exactly the secret argument goes. Returns them joined.
    public static func redact(arguments: [String]) -> String {
        var pending = false
        return arguments.map { argument -> String in
            let source = argument as NSString
            let whole = NSRange(location: 0, length: source.length)
            if pending {
                pending = false
                if !argument.hasPrefix("--") { return mark }
            }
            if let m = wholeOption.firstMatch(in: argument, range: whole), isSecret(source.substring(with: m.range(at: 1)), variable: false) {
                pending = true
                return argument
            }
            for (pattern, variable) in joinedValue {
                if let m = pattern.firstMatch(in: argument, range: whole), isSecret(source.substring(with: m.range(at: 2)), variable: variable) {
                    return source.substring(with: m.range(at: 1)) + mark
                }
            }
            if let m = headerArgument.firstMatch(in: argument, range: whole) { return source.substring(with: m.range(at: 1)) + mark }
            return redact(argument).text
        }.joined(separator: " ")
    }
}
