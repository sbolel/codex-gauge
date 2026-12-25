import Darwin
import Foundation

enum CLILaunchPolicy {
    // Homebrew installations commonly grant write access to the macOS admin group (80).
    static func trusted(_ info: stat, directory: Bool) -> Bool {
        let mode = info.st_mode
        guard info.st_uid == 0 || info.st_uid == geteuid(),
              mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              mode & 0o002 == 0, mode & 0o020 == 0 || info.st_gid == 80
        else {
            return false
        }
        return directory || mode & 0o6000 == 0
    }

    private static func trustedDirectory(_ url: URL) -> Bool {
        var current = url
        while true {
            var info = stat()
            guard stat(current.path, &info) == 0 else {
                return false
            }
            // Permit a private directory *under* the system sticky temporary directory.
            let stickyRoot = current.path != url.path && info.st_uid == 0 && info.st_mode & S_ISVTX != 0
            guard stickyRoot || trusted(info, directory: true) else {
                return false
            }
            if current.path == "/" {
                return true
            }
            current.deleteLastPathComponent()
        }
    }

    static func executable(_ path: String) -> URL? {
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        let candidate = URL(fileURLWithPath: path)
        let target = candidate.resolvingSymlinksInPath()
        var info = stat()
        guard trustedDirectory(candidate.deletingLastPathComponent()),
              trustedDirectory(target.deletingLastPathComponent()),
              lstat(target.path, &info) == 0, trusted(info, directory: false)
        else {
            return nil
        }
        return target
    }

    static func environment(from parent: [String: String]) -> [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
        let allowed = paths.compactMap { path -> String? in
            let directory = URL(fileURLWithPath: path)
            let resolved = directory.resolvingSymlinksInPath()
            guard !resolved.path.contains(":"), trustedDirectory(directory), trustedDirectory(resolved) else {
                return nil
            }
            return resolved.path
        }
        var env = [
            "HOME": home.path, "TMPDIR": FileManager.default.temporaryDirectory.path,
            "PATH": (allowed + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":"),
        ]
        for key in ["LANG", "LC_ALL", "LC_CTYPE"] {
            env[key] = parent[key]
        }
        // Never silently switch accounts for an explicitly configured Codex home.
        env["CODEX_HOME"] = parent["CODEX_HOME"]
        return env
    }
}
