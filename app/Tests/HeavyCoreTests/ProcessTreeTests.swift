// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import XCTest
@testable import HeavyCore

final class ProcessTreeTests: XCTestCase {
    func testReadsTheWholeTreeOfAJobAndNothingElse() throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/bash")
        shell.arguments = ["-c", "/bin/bash -c 'sleep 30 & wait' & sleep 30 & wait"]
        try shell.run()
        let root = shell.processIdentifier
        var found: [Int32: ProcRow] = [:]
        let deadline = Date().addingTimeInterval(5)
        repeat {
            usleep(50_000)
            found = Sampler.processes(trees: [root], alone: [getpid()], nsPerTick: 1)
        } while found.count < 5 && Date() < deadline
        defer {
            for pid in found.keys where pid != getpid() { kill(pid, SIGKILL) }
        }
        // the root, its shell and sleep, the sleep of that shell, and the process asked for alone
        XCTAssertEqual(found.count, 5)
        XCTAssertNotNil(found[getpid()])
        let below = found.filter { $0.key != root && $0.key != getpid() }
        XCTAssertTrue(below.values.allSatisfy { $0.ppid == root || below[$0.ppid] != nil })
        XCTAssertTrue(found.values.allSatisfy { $0.rss > 0 })
    }
}
