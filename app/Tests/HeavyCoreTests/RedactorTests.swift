// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

final class RedactorTests: XCTestCase {
    private func check(_ cases: [(String, String)], file: StaticString = #filePath, line: UInt = #line) {
        for (input, expected) in cases {
            let got = Redactor.redact(input)
            XCTAssertEqual(got.text, expected, input, file: file, line: line)
            XCTAssertEqual(got.redacted, input != expected, input, file: file, line: line)
        }
    }

    func testAssignments() {
        check([
            ("GITHUB_TOKEN=abc123 make", "GITHUB_TOKEN=••• make"),
            ("db_password='two words' make", "db_password=••• make"),
            (#"SECRET="a b" X=1"#, "SECRET=••• X=1"),
            ("DATABASE_URL=postgres://h/db x", "DATABASE_URL=••• x"),
            (#"API_KEY="cut off"#, "API_KEY=•••"),
            ("TOKEN=abc def", "TOKEN=••• def"),
            ("NODE_ENV=production make", "NODE_ENV=production make"),
            ("make TOKENS", "make TOKENS"),
        ])
    }

    func testOptions() {
        check([
            ("tool --token abc --verbose", "tool --token ••• --verbose"),
            ("tool --password=abc", "tool --password=•••"),
            (#"tool --client-secret "a b" x"#, "tool --client-secret ••• x"),
            ("tool --api-key\tk1", "tool --api-key\t•••"),
            ("tool --auth-type basic", "tool --auth-type basic"),
            ("tool --tokenizer fast", "tool --tokenizer fast"),
        ])
    }

    func testAddressesAndHeaders() {
        check([
            ("git clone https://user:p@ss@example.com/a.git", "git clone https://•••@example.com/a.git"),
            ("curl redis://:pw@host:6379", "curl redis://•••@host:6379"),
            ("curl http://localhost:3000/a@b", "curl http://localhost:3000/a@b"),
            ("curl -H Authorization: Bearer abc.def x", "curl -H Authorization: Bearer ••• x"),
            (#"curl -H "Authorization: xyz" u"#, #"curl -H "Authorization: •••" u"#),
            ("send Bearer abcdef123456", "send Bearer •••"),
            ("make basic tests", "make basic tests"),
        ])
    }

    func testKnownFormats() {
        for secret in ["ghp_abc123", "gho_abc", "ghs_abc", "github_pat_11AA_bb", "sk-abcdefgh1234", "xoxb-1-2-abc",
                       "AKIAABCDEFGH1234", "AIzaSyA1234567", "npm_abcdefghij1234567890", "glpat-ab_c-d",
                       "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig-_1"] {
            XCTAssertEqual(Redactor.redact("x \(secret) y").text, "x ••• y", secret)
        }
        check([
            ("run -----BEGIN RSA PRIVATE KEY----- abc -----END RSA PRIVATE KEY----- end", "run ••• end"),
            ("run -----BEGIN PRIVATE KEY----- cut", "run •••"),
            ("task-runner-configuration", "task-runner-configuration"),
            ("echo npm_config_registry npm_lifecycle_event", "echo npm_config_registry npm_lifecycle_event"),
            ("git show 3f2a9c1d4e5b6a7c8d9e0f1a2b3c4d5e6f7a8b9c", "git show 3f2a9c1d4e5b6a7c8d9e0f1a2b3c4d5e6f7a8b9c"),
        ])
    }

    func testSecretsCutInHalfByTheLog() {
        XCTAssertEqual(Redactor.redact("psql postgres://admin:hunt", cut: true).text, "psql postgres://•••")
        XCTAssertEqual(Redactor.redact("x sk-ab", cut: true).text, "x •••")
        XCTAssertEqual(Redactor.redact("x ghp_a", cut: true).text, "x •••")
        XCTAssertEqual(Redactor.redact(#"x PASSWORD="hal"#, cut: true).text, "x PASSWORD=•••")
        XCTAssertEqual(Redactor.redact("curl http://localhost:3000", cut: true).text, "curl http://localhost:3000")
    }
}
