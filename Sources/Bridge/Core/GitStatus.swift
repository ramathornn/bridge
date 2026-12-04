import Foundation

/// What the branch chip shows for a session's working directory.
struct GitSnapshot: Equatable {
    var root: String
    /// Branch name, or the short commit hash when HEAD is detached.
    var head: String
    var detached: Bool
    var changedFiles: Int
    var insertions: Int
    var deletions: Int
    var isDirty: Bool { changedFiles > 0 || insertions > 0 || deletions > 0 }
}

struct GitRef: Identifiable, Hashable {
    enum Kind { case local, remote, tag }
    /// What gets passed to `git checkout`.
    var name: String
    /// What the picker shows (remotes keep their `origin/` prefix).
    var display: String
    var kind: Kind
    var id: String { display }
}

struct GitRefs {
    var local: [GitRef] = []
    var remote: [GitRef] = []
    var tags: [GitRef] = []
    var isEmpty: Bool { local.isEmpty && remote.isEmpty && tags.isEmpty }
}

/// Runs git off the main thread. Every call is a fresh process, so nothing here holds state.
enum GitProbe {
    static func snapshot(cwd: String) async -> GitSnapshot? {
        await Task.detached(priority: .utility) { snapshotSync(cwd: cwd) }.value
    }

    static func refs(root: String) async -> GitRefs {
        await Task.detached(priority: .userInitiated) { refsSync(root: root) }.value
    }

    nonisolated private static func snapshotSync(cwd: String) -> GitSnapshot? {
        guard let head = run(["rev-parse", "--show-toplevel", "--abbrev-ref", "HEAD"], in: cwd) else { return nil }
        let lines = head.split(separator: "\n").map(String.init)
        guard let root = lines.first else { return nil }
        var name = lines.count > 1 ? lines[1] : "HEAD"
        var detached = false
        if name == "HEAD" {
            detached = true
            name = run(["rev-parse", "--short", "HEAD"], in: cwd)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "HEAD"
        }
        let status = run(["status", "--porcelain", "--untracked-files=normal"], in: cwd) ?? ""
        let changed = status.split(separator: "\n").count
        var ins = 0, del = 0
        for line in (run(["diff", "HEAD", "--numstat"], in: cwd) ?? "").split(separator: "\n") {
            let cols = line.split(separator: "\t")
            guard cols.count >= 2 else { continue }
            ins += Int(cols[0]) ?? 0      // "-" for binary files parses as nil
            del += Int(cols[1]) ?? 0
        }
        return GitSnapshot(root: root, head: name, detached: detached, changedFiles: changed, insertions: ins, deletions: del)
    }

    nonisolated private static func refsSync(root: String) -> GitRefs {
        var refs = GitRefs()
        let out = run(["for-each-ref", "--sort=-committerdate", "--format=%(refname)", "refs/heads", "refs/remotes", "refs/tags"], in: root) ?? ""
        for line in out.split(separator: "\n") {
            let full = String(line)
            if full.hasPrefix("refs/heads/") {
                let n = String(full.dropFirst("refs/heads/".count))
                refs.local.append(GitRef(name: n, display: n, kind: .local))
            } else if full.hasPrefix("refs/remotes/") {
                let n = String(full.dropFirst("refs/remotes/".count))
                guard !n.hasSuffix("/HEAD") else { continue }
                // `git checkout feat` DWIMs a tracking branch from origin/feat.
                let short = n.split(separator: "/", maxSplits: 1).last.map(String.init) ?? n
                refs.remote.append(GitRef(name: short, display: n, kind: .remote))
            } else if full.hasPrefix("refs/tags/") {
                let n = String(full.dropFirst("refs/tags/".count))
                refs.tags.append(GitRef(name: n, display: n, kind: .tag))
            }
        }
        // Hide remote branches that already have a local branch of the same name.
        let locals = Set(refs.local.map(\.name))
        refs.remote.removeAll { locals.contains($0.name) }
        return refs
    }

    nonisolated private static func run(_ args: [String], in dir: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"   // never fight the user's own git over index.lock
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
