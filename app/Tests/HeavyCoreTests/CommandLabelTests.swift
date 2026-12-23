// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

final class CommandLabelTests: XCTestCase {
    func testLabels() {
        let cases: [(String, String)] = [
            ("pnpm --filter web test", "pnpm test"),
            ("bash -c cd app && swift build -c release", "swift build"),
            ("env CI=1 npx vitest run", "vitest run"),
            ("/opt/tools/bin/make -j8", "make"),
            ("/bin/zsh -lc export CI=1; source env.sh; pnpm exec tsc --noEmit | tail -5", "tsc"),
            ("bash -l -c A=1 B=2 && true || cargo test", "cargo test"),
            ("sh -c cd app", "sh"),
            ("bash -c", "bash"),
            ("bash scripts/build-app.sh --universal", "bash build-app.sh"),
            ("bash -e run.sh -c x", "bash run.sh"),
            ("git -c core.pager=cat log", "git"),
            ("", "?"),
        ]
        for (command, label) in cases { XCTAssertEqual(CommandLabel.make(command), label, command) }
    }

    func testLongLabelIsCut() {
        let label = CommandLabel.make("a-very-long-tool-name-that-goes-on-and-on build")
        XCTAssertEqual(label.count, 28)
        XCTAssertTrue(label.hasSuffix("…"))
    }
}
