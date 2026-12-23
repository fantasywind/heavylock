// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

final class RedactorTests: XCTestCase {
    /// The cases tests/run.sh checks bin/heavy with.
    func testSharedCases() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path + "/Fixtures/redaction-cases.tsv"
        var count = 0
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            XCTAssertEqual(fields.count, 3, String(line))
            count += 1
            if fields[0] == "argv" {
                let got = Redactor.redact(arguments: fields[1].split(separator: "\u{241f}", omittingEmptySubsequences: false).map(String.init))
                XCTAssertEqual(got, fields[2], fields[1])
                // what was stored is printed through the other rules: they must leave it alone
                XCTAssertEqual(Redactor.redact(got).text, got, "stored: \(got)")
            } else {
                let got = Redactor.redact(fields[1])
                XCTAssertEqual(got.text, fields[2], fields[1])
                XCTAssertEqual(got.redacted, fields[1] != fields[2], fields[1])
                XCTAssertEqual(Redactor.redact(got.text).text, got.text, "twice: \(fields[1])")
            }
        }
        XCTAssertGreaterThan(count, 150)
    }

    /// The rules of several tools add up: the order the tools are named in changes nothing.
    func testTheOrderOfToolNamesChangesNothing() {
        func permutations(_ items: [String]) -> [[String]] {
            items.count < 2 ? [items] : items.indices.flatMap { i -> [[String]] in
                var rest = items
                let first = rest.remove(at: i)
                return permutations(rest).map { [first] + $0 }
            }
        }
        for (names, tail) in [(["curl", "mysql", "sshpass", "redis-cli"], "-phunterb -uab:cd -bk=v -a zz -p qq -u ef:gh end"),
                              (["curl", "mysql", "vault", "config"], "login tok1 set x_password tok2 -phunterb -u ab:cd end")] {
            let words = tail.components(separatedBy: " ")
            var argv = Set<String>(), flat = Set<String>()
            for order in permutations(names) {
                let head = order.joined(separator: " ") + " "
                argv.insert(String(Redactor.redact(arguments: order + words).dropFirst(head.count)))
                flat.insert(String(Redactor.redact(head + tail).text.dropFirst(head.count)))
            }
            XCTAssertEqual(argv.count, 1, "\(argv)")
            XCTAssertEqual(flat.count, 1, "\(flat)")
            for secret in ["hunterb", "ab:cd", "ef:gh", "k=v", "tok1", "tok2", "zz"] where tail.contains(secret) {
                XCTAssertFalse(argv.union(flat).contains { $0.contains(secret) }, "\(secret) \(argv) \(flat)")
            }
        }
    }

    func testSecretsCutInHalfByTheLog() {
        XCTAssertEqual(Redactor.redact("psql postgres://admin:hunt", cut: true).text, "psql postgres://•••")
        XCTAssertEqual(Redactor.redact("x sk-ab", cut: true).text, "x •••")
        XCTAssertEqual(Redactor.redact("x ghp_a", cut: true).text, "x •••")
        XCTAssertEqual(Redactor.redact(#"x PASSWORD="hal"#, cut: true).text, "x PASSWORD=•••")
        XCTAssertEqual(Redactor.redact("curl http://localhost:3000", cut: true).text, "curl http://localhost:3000")
    }
}
