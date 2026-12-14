// The server check heavyd's clients hand to LilasIPC: the client reads the peer's kernel audit token on its own
// connection and asks this verifier before it sends a byte, so a program that took over the socket sees nothing.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import LilasIPC
import Security

public struct ServerTrust: Equatable, IPCServerVerifier {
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
}
