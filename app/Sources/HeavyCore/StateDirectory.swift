// The state directory holds command lines, so it is private whoever creates it first.
// SPDX-License-Identifier: MIT
import Foundation

public enum StateDirectory {
    /// Creates the directory with mode 0700, or narrows one of ours that is wider. Parents are left alone, and a
    /// directory that cannot be narrowed is used as it is.
    public static func prepare(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if mkdir(path, 0o700) != 0 && errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
        var info = stat()
        if stat(path, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 != 0 { _ = chmod(path, 0o700) }
    }
}
