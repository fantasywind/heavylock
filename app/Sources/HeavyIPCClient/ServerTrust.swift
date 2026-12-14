// Which verifier the app hands to LilasIPC for heavyd: the vendored SecCodeServerVerifier, configured the same
// way heavyd configures its own caller policy (Team ID from the config, ad-hoc only in debug builds with HEAVY_IPC_DEV).
// SPDX-License-Identifier: MIT
import Foundation
import LilasIPC

public enum ServerTrust {
    /// Signing identifier of the daemon binary
    public static let serverIdentifier = "heavyd"

    #if DEBUG
    public static let isDebugBuild = true
    #else
    public static let isDebugBuild = false
    #endif

    /// Dev mode exists only in debug builds; a release build ignores HEAVY_IPC_DEV.
    public static func devMode(env: [String: String], isDebug: Bool = isDebugBuild) -> Bool {
        isDebug && env["HEAVY_IPC_DEV"]?.isEmpty == false
    }

    /// Without a Team ID the verifier trusts nobody, unless dev mode allows an identifier-only match.
    public static func verifier(config: [String: String], env: [String: String], isDebug: Bool = isDebugBuild) -> SecCodeServerVerifier {
        SecCodeServerVerifier(identifier: serverIdentifier, teamId: config["IPC_TEAM_ID"].flatMap { $0.isEmpty ? nil : $0 },
                              allowAdHoc: devMode(env: env, isDebug: isDebug))
    }

    /// `<state>/heavyd.sock`; `HEAVY_IPC_SOCKET` overrides it only in test or debug dev mode (as in heavyd).
    public static func socketPath(state: String, env: [String: String], isDebug: Bool = isDebugBuild) -> String {
        if let override = env["HEAVY_IPC_SOCKET"], !override.isEmpty,
           env["HEAVY_TEST"]?.isEmpty == false || devMode(env: env, isDebug: isDebug) { return override }
        return state + "/heavyd.sock"
    }
}
