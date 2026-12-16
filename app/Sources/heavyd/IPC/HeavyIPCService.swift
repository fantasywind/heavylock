// heavyd's local IPC endpoint: the vendored LilasIPC server mounted on <state>/heavyd.sock.
// Peer verification, rate limit, audit and "unsigned callers are read-only" all come from LilasIPC.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import HeavyCore
import LilasIPC
import LilasIPCServer

public final class HeavyIPCService: @unchecked Sendable {
    public static let appIdentifier = "io.github.fantasywind.heavylock"
    public static let socketFile = "heavyd.sock"

    public let server: IPCServer
    public let socketPath: String
    private let state: String
    private let detector = QueueTimeoutDetector()

    #if DEBUG
    static let isDebugBuild = true
    #else
    static let isDebugBuild = false
    #endif

    /// Dev mode (ad-hoc signed callers accepted) exists only in debug builds; a release build ignores the env.
    static func devMode(env: [String: String], isDebug: Bool = isDebugBuild) -> Bool {
        isDebug && env["HEAVY_IPC_DEV"]?.isEmpty == false
    }

    /// `<state>/heavyd.sock`. `HEAVY_IPC_SOCKET` overrides it only while `HEAVY_TEST` or `HEAVY_IPC_DEV` is set.
    static func socketPath(state: String, env: [String: String] = ProcessInfo.processInfo.environment, isDebug: Bool = isDebugBuild) -> String {
        if let override = env["HEAVY_IPC_SOCKET"], !override.isEmpty,
           env["HEAVY_TEST"]?.isEmpty == false || devMode(env: env, isDebug: isDebug) { return override }
        return state + "/" + socketFile
    }

    /// Who counts as a first-party caller. Without a Team ID the policy accepts nobody (every caller is read-only),
    /// unless `HEAVY_IPC_DEV` allows ad-hoc signed builds.
    static func peerPolicy(config: HeavyConfig, env: [String: String] = ProcessInfo.processInfo.environment, isDebug: Bool = isDebugBuild) -> PeerPolicy {
        PeerPolicy(identifiers: [appIdentifier], teamId: config.values["IPC_TEAM_ID"].flatMap { $0.isEmpty ? nil : $0 },
                   allowAdHoc: devMode(env: env, isDebug: isDebug))
    }

    public init(state: String, version: String, config: HeavyConfig = .load(), peerVerifier: PeerVerifier? = nil,
                audit: AuditLog? = nil, env: [String: String] = ProcessInfo.processInfo.environment) {
        self.state = state
        socketPath = Self.socketPath(state: state, env: env)
        let control = QueueControl(state: state)
        let registry = ActionRegistry()
        HeavyItems.metricNames.forEach(registry.registerMetric)
        HeavyItems.itemKinds.forEach(registry.registerItem)
        registry.registerEventType(QueueTimeoutDetector.eventType)
        Self.register(registry, control: control)

        let box = Box()
        let insecure = Self.devMode(env: env)
        server = IPCServer(configuration: IPCServerConfiguration(
            tool: "heavy", version: version, registry: registry,
            authorizer: PeerOrReadOnlyAuthorizer(),
            peerVerifier: peerVerifier ?? SecCodePeerVerifier(policy: Self.peerPolicy(config: config, env: env)),
            status: {
                HeavyItems.status(
                    from: box.get(), insecure: insecure,
                    queueTimeoutSecs: HeavyConfig.load().int("QUEUE_TIMEOUT_SECS", QueueTimeoutDetector.defaultTimeoutSecs))
            },
            config: HeavyConfigProvider(),
            audit: audit ?? FileAuditLog(path: state + "/ipc-audit.log")))
        self.box = box
    }

    private let box: Box

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Snapshot?
        func get() -> Snapshot? { lock.withLock { value } }
        func set(_ snapshot: Snapshot) { lock.withLock { value = snapshot } }
    }

    static func register(_ registry: ActionRegistry, control: QueueControl) {
        @Sendable func pid(_ args: ActionArgs) throws -> Int32 {
            guard case .number(let n)? = args["pid"], n == n.rounded(), n > 1, n < Double(Int32.max) else {
                throw IPCServerError(code: IPCErrorCode.invalidParams, message: "pid must be a whole number")
            }
            return Int32(n)
        }
        @Sendable func outcome(_ work: () throws -> String) -> ActionOutcome {
            do { return ActionOutcome(ok: true, summary: try work()) } catch let error as QueueControlError {
                return ActionOutcome(ok: false, summary: String(error.message.prefix(IPCProtocol.eventBodyMaxLength)))
            } catch { return ActionOutcome(ok: false, summary: "failed") }
        }
        try? registry.registerAction(CapabilityAction(id: "heavy.job.bump", title: "Move a queued job to the front")) { args in
            let target = try pid(args)
            return outcome { try control.bump(pid: target) }
        }
        try? registry.registerAction(CapabilityAction(id: "heavy.job.cancel", title: "Cancel a queued job")) { args in
            let target = try pid(args)
            return outcome { try control.cancel(pid: target) }
        }
    }

    /// Bind the socket. The state directory is narrowed to 0700 first (the server refuses a looser one).
    public func start() throws {
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        let directory = (socketPath as NSString).deletingLastPathComponent
        if directory == state { chmod(state, 0o700) }
        try server.listen(path: socketPath)
    }

    public func stop() { server.stop() }

    /// Feed one sample: refreshes `status` and publishes queue-timeout events when notifications are on.
    @discardableResult
    public func ingest(_ snapshot: Snapshot, config: HeavyConfig = .load()) -> [Event] {
        box.set(snapshot)
        let notify = HeavyConfigProvider.read(config)["NOTIFY"] == .bool(true)
        let timeout = config.int("QUEUE_TIMEOUT_SECS", QueueTimeoutDetector.defaultTimeoutSecs)
        let events = detector.observe(snapshot, timeout: timeout)
        guard notify else { return [] }
        events.forEach { server.publish($0) }
        return events
    }
}

/// A verified first-party peer may do everything; any other caller (no pairing here) is read-only.
struct PeerOrReadOnlyAuthorizer: Authorizer {
    func authorize(_ request: AuthRequest) -> AuthDecision {
        request.credentials.peer != nil ? .allowed(.verifiedPeer) : ReadOnlyAuthorizer().authorize(request)
    }
}
