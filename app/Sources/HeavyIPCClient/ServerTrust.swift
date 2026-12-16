// Where the app finds heavyd's socket. Trust is same-user (socket 0600, directory 0700), checked by LilasIPC (ADR 0114).
// SPDX-License-Identifier: MIT
import Foundation
import LilasIPC

public enum ServerTrust {
    #if DEBUG
    public static let isDebugBuild = true
    #else
    public static let isDebugBuild = false
    #endif

    /// Dev mode exists only in debug builds; a release build ignores HEAVY_IPC_DEV.
    public static func devMode(env: [String: String], isDebug: Bool = isDebugBuild) -> Bool {
        isDebug && env["HEAVY_IPC_DEV"]?.isEmpty == false
    }

    /// `<state>/heavyd.sock`; `HEAVY_IPC_SOCKET` overrides it only in test or debug dev mode (as in heavyd).
    public static func socketPath(state: String, env: [String: String], isDebug: Bool = isDebugBuild) -> String {
        if let override = env["HEAVY_IPC_SOCKET"], !override.isEmpty,
           env["HEAVY_TEST"]?.isEmpty == false || devMode(env: env, isDebug: isDebug) { return override }
        return state + "/heavyd.sock"
    }
}
