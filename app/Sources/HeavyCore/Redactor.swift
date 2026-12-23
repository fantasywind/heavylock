// Hides likely secrets in command lines before they leave the machine-readable commands. Nothing is guessed from
// randomness: a secret without a telling name and without a known format stays visible.
// SPDX-License-Identifier: MIT
import Foundation

public enum Redactor {
    public static let mark = "•••"

    private struct Rule {
        let regex: NSRegularExpression
        let template: String
    }

    private static func rule(_ pattern: String, _ template: String = mark) -> Rule {
        Rule(regex: try! NSRegularExpression(pattern: pattern), template: template)
    }

    /// a quoted value (to its closing quote, or to the end when that was cut off), or else up to the next blank
    private static let value = #"(?:"[^"]*(?:"|$)|'[^']*(?:'|$)|[^\s"']+)"#
    private static let secretName = "TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|COOKIE|API_KEY|APIKEY|ACCESS_KEY|PRIVATE_KEY|AUTH|DATABASE_URL|DSN"

    private static let rules: [Rule] = [
        rule(#"-----BEGIN [A-Z0-9 ]*KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*KEY-----|$)"#),
        rule(#"(?i)(authorization["']?\s*[:=]\s*["']?(?:(?:bearer|basic|token|apikey)\s+)?)(?!(?:bearer|basic|token|apikey)\s)[^\s"']+"#, "$1\(mark)"),
        rule(#"\b((?:Bearer|bearer|Basic)\s+)[A-Za-z0-9._~+/=-]{6,}"#, "$1\(mark)"),
        rule("(?i)([A-Za-z0-9_.-]*(?:\(secretName))[A-Za-z0-9_]*=)\(value)", "$1\(mark)"),
        rule("(--(?:token|password|passwd|secret|api-key|access-key|auth|client-secret)(?:=|\\s+))(?!\(mark))\(value)", "$1\(mark)"),
        rule(#"([A-Za-z][A-Za-z0-9+.-]*://)[^/\s"']+@"#, "$1\(mark)@"),
        rule(#"\b(?:gh[pousr]_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+|sk-[A-Za-z0-9_-]{8,}|xox[a-z]-[A-Za-z0-9-]+|AKIA[0-9A-Z]{8,}|AIza[0-9A-Za-z_-]{8,}|npm_[A-Za-z0-9]{16,}|glpat-[A-Za-z0-9_-]+|eyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*){0,2})"#),
    ]

    /// only for commands that were already cut short: the cut may have removed what the rules above look for
    private static let cutRules: [Rule] = [
        rule(#"([A-Za-z][A-Za-z0-9+.-]*://)[^/\s:@"']+:(?![0-9]+$)[^/\s@"']+$"#, "$1\(mark)"),
        rule(#"\b(?:sk-|AKIA|AIza|npm_)[A-Za-z0-9_-]+$"#),
    ]

    /// `cut`: the text was truncated before it got here.
    public static func redact(_ text: String, cut: Bool = false) -> (text: String, redacted: Bool) {
        var out = text
        var hit = false
        for r in cut ? rules + cutRules : rules {
            let range = NSRange(out.startIndex..., in: out)
            guard r.regex.firstMatch(in: out, range: range) != nil else { continue }
            out = r.regex.stringByReplacingMatches(in: out, range: range, withTemplate: r.template)
            hit = true
        }
        return (out, hit)
    }
}
