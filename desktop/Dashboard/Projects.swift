import AppKit

struct Commit: Identifiable, Equatable, Sendable {
    let id: String
    let at: Date
    let message: String
}

struct Project: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let path: URL
    let remote: URL?
    let branch: String
    let unsaved: Int
    let commits: [Commit]
    let icon: URL?

    var last: Date { commits.first?.at ?? .distantPast }

    /// Commits a week for the last twelve, oldest first.
    var weeks: [Int] {
        var out = Array(repeating: 0, count: 12)
        for c in commits {
            let back = Int(Date().timeIntervalSince(c.at) / (7 * 86400))
            if (0..<12).contains(back) { out[11 - back] += 1 }
        }
        return out
    }
    var thisMonth: Int { commits.count { $0.at > Date().addingTimeInterval(-30 * 86400) } }
}

/// The git projects in your home folder and ~/Development that have commits of yours. Worktrees and
/// extra clones of one repository count as one project.
enum ProjectScanner {
    private static let git = "/usr/bin/git"

    static func scan() async -> [Project] {
        let fm = FileManager.default
        let folders = [Shell.home, Shell.home.appendingPathComponent("Development")]
            .flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [] }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent(".git").path) }
        let email = (await Shell.output(git, ["config", "--global", "user.email"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let found = await withTaskGroup(of: Project?.self) { group in
            for folder in folders { group.addTask { await read(folder, email: email) } }
            return await group.reduce(into: [Project]()) { if let p = $1 { $0.append(p) } }
        }
        return Dictionary(grouping: found, by: \.id).values.map { copies in
            // The main checkout (its .git is a folder) stands for the project; the newest work decides the rest.
            let main = copies.min { a, b in
                (isWorktree(a.path) ? 1 : 0, -a.last.timeIntervalSince1970) < (isWorktree(b.path) ? 1 : 0, -b.last.timeIntervalSince1970)
            }!
            var seen = Set<String>()
            let commits = copies.flatMap(\.commits).filter { seen.insert($0.id).inserted }.sorted { $0.at > $1.at }
            return Project(id: main.id, name: main.name, path: main.path, remote: main.remote, branch: main.branch,
                           unsaved: main.unsaved, commits: commits, icon: main.icon ?? copies.compactMap(\.icon).first)
        }
        .sorted { $0.last > $1.last }
    }

    private static func isWorktree(_ folder: URL) -> Bool {
        var directory: ObjCBool = false
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path, isDirectory: &directory)
        return !directory.boolValue
    }

    private static func read(_ folder: URL, email: String) async -> Project? {
        @Sendable func run(_ args: String...) async -> String {
            (await Shell.output(git, args, in: folder) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Someone else's repository, cloned to look at.
        if !email.isEmpty, await run("log", "--all", "-1", "--format=%H", "--author=\(email)").isEmpty { return nil }
        async let log = run("log", "--all", "--no-merges", "-n", "400", "--format=%H%x09%ct%x09%s")
        async let branch = run("branch", "--show-current")
        async let status = run("status", "--porcelain")
        async let origin = run("remote", "get-url", "origin")
        let commits = await log.split(separator: "\n").compactMap { line -> Commit? in
            let parts = line.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3, let at = TimeInterval(parts[1]) else { return nil }
            return Commit(id: String(parts[0]), at: Date(timeIntervalSince1970: at), message: String(parts[2]))
        }
        guard !commits.isEmpty else { return nil }

        var web: URL?
        var raw = await origin
        if raw.hasPrefix("git@") { raw = "https://" + raw.dropFirst(4).replacingOccurrences(of: ":", with: "/") }
        if raw.hasSuffix(".git") { raw.removeLast(4) }
        if var parts = URLComponents(string: raw), parts.scheme == "https" {
            // Never carry a token saved in a remote's address.
            parts.user = nil; parts.password = nil
            web = parts.url
        }
        let slug = web?.lastPathComponent ?? folder.lastPathComponent
        let name = slug.split(whereSeparator: { "-_ ".contains($0) }).map { word in
            ["tv", "ios", "nyc", "mcp"].contains(word.lowercased()) ? (word.lowercased() == "ios" ? "iOS" : word.uppercased()) : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
        return Project(id: web?.absoluteString.lowercased() ?? folder.path, name: name, path: folder, remote: web, branch: await branch,
                       unsaved: await status.split(separator: "\n").count, commits: commits, icon: icon(in: folder))
    }

    /// The project's own icon: an app icon, or a web app's.
    private static func icon(in folder: URL) -> URL? {
        let skip: Set = ["node_modules", "DerivedData", "build", "Pods", "dist", "out", "demo-video", "vendor"]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return nil }
        var best: (rank: Int, url: URL)?
        for case let url as URL in walk {
            if walk.level > 6 || skip.contains(url.lastPathComponent) { walk.skipDescendants(); continue }
            let file = url.lastPathComponent.lowercased(), parent = url.deletingLastPathComponent().lastPathComponent
            let rank: Int
            if parent == "AppIcon.appiconset", file.hasSuffix(".png") { rank = 0 }
            else if ["square-logo.png", "apple-icon.png", "apple-touch-icon.png"].contains(file) { rank = 1 }
            else if ["icon.png", "logo.png", "ic_launcher.png"].contains(file) { rank = 2 }
            else if file == "favicon.ico" { rank = 3 }
            else { continue }
            if rank < best?.rank ?? .max { best = (rank, url) }
            if rank == 0 { break }
        }
        return best?.url
    }
}
