// Checks that the program on heavyd.sock is the signed heavyd before the app sends anything to it.
// The vendored client has no server check yet; this runs the same test on its own connection (kernel peer
// token plus SecCode requirement). When the vendored package is re-synced with the built-in verifier,
// replace this with it and the gap between this check and the client's own connection disappears.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import Security

public struct ServerTrust: Equatable {
    /// Signing identifier of the daemon binary
    public static let serverIdentifier = "heavyd"

    public let requirement: String?

    /// Same rule as the server's own peer policy: a Team ID pins the Developer ID chain; without one nobody is
    /// trusted unless `allowAdHoc` (HEAVY_IPC_DEV in a debug build) accepts an identifier-only match.
    public init(identifier: String = serverIdentifier, teamId: String?, allowAdHoc: Bool) {
        let plain = { (value: String) -> Bool in
            !value.isEmpty && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0) }
        }
        let team = teamId.flatMap { $0.isEmpty ? nil : $0 }
        guard plain(identifier), team.map(plain) ?? true else { requirement = nil; return }
        if let team {
            requirement = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        } else {
            requirement = allowAdHoc ? "identifier \"\(identifier)\"" : nil
        }
    }

    #if DEBUG
    public static let isDebugBuild = true
    #else
    public static let isDebugBuild = false
    #endif

    /// Dev mode exists only in debug builds; a release build ignores HEAVY_IPC_DEV.
    public static func devMode(env: [String: String], isDebug: Bool = isDebugBuild) -> Bool {
        isDebug && env["HEAVY_IPC_DEV"]?.isEmpty == false
    }

    public static func from(config: [String: String], env: [String: String], isDebug: Bool = isDebugBuild) -> ServerTrust {
        ServerTrust(teamId: config["IPC_TEAM_ID"], allowAdHoc: devMode(env: env, isDebug: isDebug))
    }

    /// `<state>/heavyd.sock`; `HEAVY_IPC_SOCKET` overrides it only in test or debug dev mode (as in heavyd).
    public static func socketPath(state: String, env: [String: String], isDebug: Bool = isDebugBuild) -> String {
        if let override = env["HEAVY_IPC_SOCKET"], !override.isEmpty,
           env["HEAVY_TEST"]?.isEmpty == false || devMode(env: env, isDebug: isDebug) { return override }
        return state + "/heavyd.sock"
    }

    /// Whether the code behind this audit token satisfies the requirement (dynamic and strict static check).
    public func isTrusted(auditToken: Data?) -> Bool {
        guard let auditToken, let requirement else { return false }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: auditToken] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var parsed: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess, let parsed else { return false }
        let strict = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecCodeCheckValidity(code, [], parsed) == errSecSuccess
            && SecStaticCodeCheckValidity(staticCode, strict, parsed) == errSecSuccess
    }

    /// Connect, read the peer's audit token, close. nil when the socket cannot be reached at all.
    public static func peerToken(path: String) -> (reachable: Bool, token: Data?) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return (false, nil) }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return (false, nil) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return (false, nil) }
        var token = Data(count: MemoryLayout<audit_token_t>.size)
        var length = socklen_t(token.count)
        let status = token.withUnsafeMutableBytes { getsockopt(fd, 0, 0x006, $0.baseAddress, &length) }
        return (true, status == 0 && Int(length) == MemoryLayout<audit_token_t>.size ? token : nil)
    }

    public func verifyServer(path: String) -> ServerCheck {
        let peer = Self.peerToken(path: path)
        guard peer.reachable else { return .unreachable }
        return isTrusted(auditToken: peer.token) ? .trusted : .untrusted
    }
}

public enum ServerCheck: Equatable { case trusted, untrusted, unreachable }
