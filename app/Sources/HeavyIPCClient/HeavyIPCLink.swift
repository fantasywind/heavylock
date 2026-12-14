// The app's connection to heavyd: status polling, event subscription, commands, all with reconnect backoff.
// SPDX-License-Identifier: MIT
import Foundation
import HeavyCore
import LilasIPC

public enum LinkOutcome {
    case status(StatusResult)
    case unavailable(LinkFailure)
}

public final class HeavyIPCLink: @unchecked Sendable {
    public static let clientName = "HeavyLock"

    public let socketPath: String
    private let trust: ServerTrust
    private let clientVersion: String?
    private let lock = NSLock()
    private var backoff = Backoff()
    private var eventTask: _Concurrency.Task<Void, Never>?
    private var client: IPCClient?

    public init(state: String, config: [String: String], env: [String: String] = ProcessInfo.processInfo.environment, clientVersion: String? = nil) {
        socketPath = ServerTrust.socketPath(state: state, env: env)
        trust = ServerTrust.from(config: config, env: env)
        self.clientVersion = clientVersion
    }

    public convenience init(config: HeavyConfig = .load(), clientVersion: String? = nil) {
        self.init(state: config.state, config: config.values, clientVersion: clientVersion)
    }

    private func currentClient() -> IPCClient {
        lock.withLock {
            if let client { return client }
            let made = IPCClient(socketPath: socketPath, clientName: Self.clientName, clientVersion: clientVersion, timeoutMs: 3000)
            client = made
            return made
        }
    }

    private func fail(_ failure: LinkFailure, now: Double) -> LinkOutcome {
        lock.withLock {
            client = nil
            if failure != .noDaemon { backoff.failed(at: now) }   // a missing socket costs one lstat, so no delay
        }
        return .unavailable(failure)
    }

    /// Verify the server, then read `status` (which carries the metrics and the job items).
    public func fetch(now: Double = Date().timeIntervalSince1970) async -> LinkOutcome {
        guard lock.withLock({ backoff.ready(at: now) }) else { return .unavailable(.backoff) }
        if let failure = preflight() { return fail(failure, now: now) }
        do {
            let status = try await currentClient().status()
            lock.withLock { backoff.succeeded() }
            return .status(status)
        } catch {
            return fail(Self.failure(error), now: now)
        }
    }

    /// nil when the server is reachable and trusted.
    func preflight() -> LinkFailure? {
        do { try SocketSecurity.check(path: socketPath) } catch let IPCError.unavailable(reason) {
            return reason == .noSocket || reason == .refused ? .noDaemon : .transport("\(reason)")
        } catch { return .transport("\(error)") }
        switch trust.verifyServer(path: socketPath) {
        case .trusted: return nil
        case .untrusted: return .untrustedServer
        case .unreachable: return .noDaemon
        }
    }

    static func failure(_ error: Error) -> LinkFailure {
        if case IPCError.unavailable(let reason) = error {
            return reason == .noSocket || reason == .refused ? .noDaemon : .transport("\(reason)")
        }
        return .transport("\(error)")
    }

    /// Run a daemon action (for example `heavy.job.bump`) on a queued job. Needs a first-party signed caller.
    public func invoke(action: String, pid: Int) async throws -> InvokeResult {
        if let failure = preflight() { throw LinkError.unavailable(failure) }
        return try await currentClient().invoke(action: action, args: ["pid": .number(Double(pid))])
    }

    /// Keep one subscription open and call `onEvent` for each event; reconnect with backoff when it ends.
    public func startEvents(onEvent: @escaping @Sendable (Event) -> Void) {
        lock.withLock {
            guard eventTask == nil else { return }
            eventTask = _Concurrency.Task.detached { [weak self] in
                var retry = Backoff()
                while !_Concurrency.Task.isCancelled, let self {
                    let now = Date().timeIntervalSince1970
                    if self.preflight() == nil {
                        do {
                            let subscription = try await self.currentClient().subscribe()
                            retry.succeeded()
                            for await event in subscription.events { onEvent(event) }
                        } catch {}
                    }
                    retry.failed(at: now)
                    try? await _Concurrency.Task.sleep(nanoseconds: UInt64(retry.delay * 1_000_000_000))
                }
            }
        }
    }

    public func stopEvents() {
        lock.withLock { eventTask?.cancel(); eventTask = nil }
    }
}

public enum LinkError: Error, Equatable { case unavailable(LinkFailure) }
