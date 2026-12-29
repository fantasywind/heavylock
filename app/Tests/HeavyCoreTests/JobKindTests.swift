import XCTest
@testable import HeavyCore

final class JobKindTests: XCTestCase {
    private func kind(_ command: String, observed: String? = nil, rules: String = "") -> JobKind {
        Classifier(KindRules(rules)).kind(command, observed: observed)
    }

    func testCommandLines() {
        let cases: [(String, JobKind)] = [
            ("pnpm test", .test), ("pnpm --filter web test:unit --watch=false", .test), ("npm run test:e2e", .e2e),
            ("yarn", .install), ("npm ci", .install), ("pip3 install -r requirements.txt", .install),
            ("pnpm typecheck", .typecheck), ("pnpm type-check", .typecheck), ("pnpm run lint --fix", .lint), ("pnpm build", .build),
            ("npx playwright test", .e2e), ("npx playwright install chromium", .install),
            ("node_modules/.bin/tsc -p tsconfig.json --noEmit", .typecheck),
            ("node --max-old-space-size=4096 node_modules/jest/bin/jest.js src/a.spec.ts", .test),
            ("node node_modules/typescript/bin/tsc -b", .typecheck), ("node node_modules/vitest/vitest.mjs run", .test),
            ("bash -c cd web && node_modules/.bin/vitest run", .test), ("/bin/zsh -lc 'export CI=1; pnpm lint'", .lint),
            ("env CI=1 timeout 600 npx jest --maxWorkers=2", .test), ("python3 -m pytest -q", .test), ("python -m mypy src", .typecheck),
            ("swift build -c release", .build), ("swift test --filter Sample", .test), ("xcodebuild -scheme Sample test", .test),
            ("xcodebuild -scheme Sample", .build), ("cargo check", .typecheck), ("cargo clippy", .lint), ("go test ./...", .test),
            ("make", .build), ("make lint", .lint), ("docker build -t sample .", .build), ("turbo run test", .test),
            ("pnpm install && pnpm build && pnpm test", .test),
            ("nice -n 10 pnpm build", .build), ("env -u CI pnpm test", .test), ("timeout -k 5 600 pnpm test", .test),
            ("yarn workspace web test", .test), ("yarn workspace web add left-pad", .install),
            ("bash deploy.sh", .script), ("bash -c for f in *; do convert $f; done", .script), ("./tools/report.py", .script),
            ("python3 -c \"import x; test(x)\"", .script), ("node scripts/seed.js", .script), ("pnpm seed", .script),
            ("bash run-tests.sh", .test), ("zsh /tmp/sample/build-app.sh", .build),
            ("git fetch --all", .other), ("curl -s https://example.com", .other), ("sleep 5", .other), ("", .other),
        ]
        for (command, expected) in cases { XCTAssertEqual(kind(command), expected, command) }
    }

    func testWhatRanSpeaksOnlyWhenTheCommandDoesNot() {
        let observed = "build:2,typecheck:30"
        XCTAssertEqual(kind("bash check.sh", observed: observed), .typecheck)
        XCTAssertEqual(kind("pnpm verify", observed: observed), .typecheck)
        XCTAssertEqual(kind("./run", observed: "test:12"), .test)
        // a file name is only a guess
        XCTAssertEqual(kind("bash build-all.sh", observed: "test:12,build:1"), .test)
        XCTAssertEqual(kind("make", observed: "test:12"), .test)
        // the command says what it is for
        XCTAssertEqual(kind("pnpm build", observed: observed), .build)
        XCTAssertEqual(kind("pnpm install", observed: "build:40"), .install)
        // too little to tell
        XCTAssertEqual(kind("bash check.sh", observed: "lint:0.05"), .script)
    }

    func testRulesComeFirst() {
        let rules = "include foo\nkind e2e smoke\\.sh\nkind nonsense x\nkind lint ^check-all"
        XCTAssertEqual(kind("bash smoke.sh", observed: "test:9", rules: rules), .e2e)
        XCTAssertEqual(kind("check-all --fast", rules: rules), .lint)
        XCTAssertEqual(kind("pnpm test", rules: rules), .test)
    }

    func testARuleThatTakesForeverIsGivenUp() {
        let classifier = Classifier(KindRules("kind e2e (a+)+$\nkind lint (\nkind build ^bash a"))
        let started = Date()
        for i in 0..<20 {
            XCTAssertEqual(classifier.kind("bash " + String(repeating: "a", count: 60) + "!\(i)", observed: nil), .build)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), KindRules.budget * 6)
    }

    func testPrograms() {
        func process(_ argv: String...) -> String? { JobKind.process(argv).map { "\($0.kind.rawValue)\($0.strong ? "" : "?")" } }
        XCTAssertEqual(process("node", "/w/node_modules/.bin/tsc", "--noEmit"), "typecheck")
        XCTAssertEqual(process("node", "/w/node_modules/.pnpm/jest@29/node_modules/jest/bin/jest.js"), "test")
        XCTAssertEqual(process("node (vitest 2)"), "test")
        XCTAssertEqual(process("/usr/bin/python3", "-m", "pytest"), "test")
        XCTAssertEqual(process("/Applications/Xcode.app/usr/bin/xcodebuild", "-scheme", "Sample", "build-for-testing"), "build")
        XCTAssertEqual(process("/usr/bin/swift-test"), "test")
        XCTAssertEqual(process("swift-frontend", "-c", "a.swift"), "build?")
        XCTAssertEqual(process("make", "all"), "build?")
        XCTAssertEqual(process("node", "/opt/pnpm/bin/pnpm.cjs", "install"), "install")
        // a package script, a shell and a plain program say nothing: what they start does
        XCTAssertNil(process("node", "/opt/pnpm/bin/pnpm.cjs", "test"))
        XCTAssertNil(process("npm", "run", "build"))
        XCTAssertNil(process("bash", "-c", "pnpm test"))
        XCTAssertNil(process("python3", "seed_test_data.py"))
        XCTAssertNil(process("git", "status"))
    }

    func testSecondsRoundTrip() {
        XCTAssertEqual(JobKind.encode([.test: 12.345, .build: 1]), "build:1.0,test:12.35")
        XCTAssertEqual(JobKind.decode("build:1.0,test:12.35"), [.build: 1, .test: 12.35])
        XCTAssertNil(JobKind.observed(nil))
    }

    // MARK: Sampler

    /// A script that says nothing is told by what it starts: here a process that calls itself a type checker.
    func testTheSamplerKeepsTheKindOfWhatAScriptRuns() throws {
        let dir = NSTemporaryDirectory() + "heavycore-kind-\(UUID().uuidString)"
        let tools = dir + "/node_modules/.bin"
        try FileManager.default.createDirectory(atPath: tools, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "while :; do :; done\n".write(toFile: tools + "/tsc", atomically: true, encoding: .utf8)
        let job = Process()
        job.executableURL = URL(fileURLWithPath: "/bin/bash")
        // argv[0] is what the kernel reports, so this shell looks like `node …/node_modules/.bin/tsc`
        job.arguments = ["-c", "(exec -a node /bin/bash \(tools)/tsc) & echo $!; wait"]
        let pipe = Pipe()
        job.standardOutput = pipe
        try job.run()
        let child = Int32(String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        defer {
            if let child { kill(child, SIGKILL) }
            job.terminate()
        }
        let holder = dir + "/holders/h-\(job.processIdentifier)"
        try FileManager.default.createDirectory(atPath: holder, withIntermediateDirectories: true)
        try "\(dir) :: bash check.sh\n".write(toFile: holder + "/cmd", atomically: true, encoding: .utf8)
        try "\(job.processIdentifier)\n".write(toFile: holder + "/pid", atomically: true, encoding: .utf8)

        setenv("HEAVY_HOME", dir, 1)
        defer { unsetenv("HEAVY_HOME") }
        let sampler = Sampler()
        sampler.persistInterval = 0.5
        for _ in 0..<5 {
            _ = sampler.tick()
            Thread.sleep(forTimeInterval: 0.3)
        }
        let stored = sampler.db?.rows("SELECT kind_cpu FROM tasks").first?.first as? String
        XCTAssertEqual(JobKind.observed(stored), .typecheck, stored ?? "nothing")
    }
}
