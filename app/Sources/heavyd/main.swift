// heavyd: headless sampler for the `heavy` gate. Does what HeavyLock.app's sampler does (one sample per second,
// 5-second aggregates into <state>/stats.db) and publishes each snapshot for the app to display.
//   heavyd              sample until terminated; the state directory follows HEAVY_HOME / the config file
//   heavyd --once       take two samples one second apart, publish, exit (used by tests)
//   heavyd --version
//   heavyd query …      read-only commands behind `heavy stats | history | show` (HeavyCore/Query)
// SPDX-License-Identifier: MIT
import Darwin
import Dispatch
import Foundation
import HeavyCore
import HeavyIPC

let heavydVersion = "0.4.0"
let args = CommandLine.arguments
// first of all: a query builds no sampler, takes no lock and opens no socket
if args.count > 1 && args[1] == "query" {
    let answer = Query.run(Array(args.dropFirst(2)), QueryContext(version: heavydVersion))
    print(answer.output)
    exit(answer.status)
}
if args.contains("--version") { print("heavyd \(heavydVersion)"); exit(0) }

// A client that hung up before it was accepted leaves a socket on which SO_NOSIGPIPE cannot be set, and answering it
// would end the process. A handler, not SIG_IGN: child processes start with the default again.
signal(SIGPIPE) { _ in }

let sampler = Sampler()
let state = sampler.state

guard let lockFd = DaemonLink.acquireLock(state: state) else {
    FileHandle.standardError.write(Data("heavyd: another heavyd already samples \(state)\n".utf8))
    exit(75)
}
_ = lockFd

// --once is a sampling probe for tests: it exposes no socket
let ipc: HeavyIPCService? = args.contains("--once") ? nil : HeavyIPCService(state: state, version: heavydVersion)
do { try ipc?.start() } catch {
    FileHandle.standardError.write(Data("heavyd: IPC disabled: \(error)\n".utf8))
}

func sampleOnce() {
    do {
        let snapshot = sampler.tick()
        try DaemonLink.publish(state: state, snapshot: snapshot, version: heavydVersion)
        ipc?.ingest(snapshot)
    }
    catch { FileHandle.standardError.write(Data("heavyd: cannot write snapshot: \(error.localizedDescription)\n".utf8)) }
}

if args.contains("--once") {
    sampleOnce()
    Thread.sleep(forTimeInterval: 1)
    sampleOnce()
    DaemonLink.retire(state: state)
    exit(0)
}

func shutdown() -> Never {
    ipc?.stop()
    DaemonLink.retire(state: state)
    exit(0)
}
for sig in [SIGTERM, SIGINT] { signal(sig, SIG_IGN) }
let signalSources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { shutdown() }
    source.resume()
    return source
}
_ = signalSources

let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "heavyd.sample", qos: .userInitiated))
timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
timer.setEventHandler { sampleOnce() }
timer.resume()
dispatchMain()
