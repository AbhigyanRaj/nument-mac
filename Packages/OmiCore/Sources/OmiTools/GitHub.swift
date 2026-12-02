import Foundation
import OmiBridge
import OmiFoundation

/// The owner's GitHub without a browser: `gh` when signed in, else GitHub's public API, else a local clone.
/// Read-only. Used for "my repos", "the last commits of nument-mac", "the 7th commit".
public struct GitHubTools: Sendable {
    public struct Repo: Sendable, Equatable {
        public var fullName: String      // "AbhigyanRaj/nument-mac"
        public var localPath: String?
        public var pushedAt: String?
        public init(fullName: String, localPath: String? = nil, pushedAt: String? = nil) {
            self.fullName = fullName
            self.localPath = localPath
            self.pushedAt = pushedAt
        }
        public var name: String { fullName.split(separator: "/").last.map(String.init) ?? fullName }
        public var url: String { "https://github.com/\(fullName)" }
    }

    public struct Commit: Sendable, Equatable {
        public var sha: String
        public var message: String
        public var author: String
        public var date: String
    }

    /// Runs a command; returns its exit code and stdout.
    public typealias Shell = @Sendable (_ command: String, _ cwd: String?) async -> (code: Int32, out: String)
    public typealias Fetch = @Sendable (_ url: URL) async -> Data?

    let shell: Shell
    let fetch: Fetch
    let localRepos: @Sendable () -> [(path: String, remote: String)]

    public init(shell: @escaping Shell, fetch: @escaping Fetch = GitHubTools.httpGet,
                localRepos: @escaping @Sendable () -> [(path: String, remote: String)]) {
        self.shell = shell
        self.fetch = fetch
        self.localRepos = localRepos
    }

    // MARK: owner and repos

    /// "AbhigyanRaj/nument-mac" from a remote URL (https or ssh); nil for other hosts.
    public static func fullName(fromRemote remote: String) -> String? {
        let r = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = r.range(of: "github.com[:/]", options: .regularExpression) else { return nil }
        var path = String(r[range.upperBound...])
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        return "\(parts[0])/\(parts[1])"
    }

    /// Local clones of GitHub repos.
    public func localGitHubRepos() -> [Repo] {
        localRepos().compactMap { r in Self.fullName(fromRemote: r.remote).map { Repo(fullName: $0, localPath: r.path) } }
    }

    /// The owner's login: `gh` when signed in, else the most common owner among local clones.
    public func owner() async -> String? {
        let out = await shell("gh api user --jq .login", nil)
        if out.code == 0, !out.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return out.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let owners = localGitHubRepos().compactMap { $0.fullName.split(separator: "/").first.map(String.init) }
        return Dictionary(owners.map { ($0, 1) }, uniquingKeysWith: +).max { $0.value < $1.value }?.key
    }

    /// The owner's repos, most recently pushed first (API), plus local clones the API didn't list (private ones).
    public func repos(owner: String) async -> [Repo] {
        var out: [Repo] = []
        let gh = await shell("gh repo list \(Self.quote(owner)) --limit 50 --json nameWithOwner,pushedAt --jq '.[] | .nameWithOwner + \" \" + .pushedAt'", nil)
        if gh.code == 0 {
            out = gh.out.split(separator: "\n").map { line in
                let p = line.split(separator: " ")
                return Repo(fullName: String(p[0]), pushedAt: p.count > 1 ? String(p[1]) : nil)
            }
        } else if let data = await fetch(URL(string: "https://api.github.com/users/\(owner)/repos?sort=pushed&per_page=50")!),
                  let list = (try? JSONDecoder().decode(JSONValue.self, from: data))?.arrayValue {
            out = list.compactMap { r in r["full_name"]?.stringValue.map { Repo(fullName: $0, pushedAt: r["pushed_at"]?.stringValue) } }
        }
        let local = localGitHubRepos()
        for i in out.indices { out[i].localPath = local.first { $0.fullName.lowercased() == out[i].fullName.lowercased() }?.localPath }
        for l in local where !out.contains(where: { $0.fullName.lowercased() == l.fullName.lowercased() }) { out.append(l) }
        return out
    }

    /// Best repo for a spoken name ("nument mac", "voicely"): exact name, then words in order, then contains.
    public static func match(_ spoken: String, in repos: [Repo]) -> Repo? {
        let norm: (String) -> String = { $0.lowercased().replacingOccurrences(of: #"[^a-z0-9]"#, with: "", options: .regularExpression) }
        let q = norm(spoken.replacingOccurrences(of: #"(?i)\b(project|repo|repository|my)\b"#, with: "", options: .regularExpression))
        guard !q.isEmpty else { return nil }
        if spoken.contains("/"), let exact = repos.first(where: { $0.fullName.lowercased() == spoken.lowercased() }) { return exact }
        return repos.first { norm($0.name) == q } ?? repos.first { norm($0.name).hasPrefix(q) } ?? repos.first { norm($0.name).contains(q) }
            ?? repos.first { q.contains(norm($0.name)) && norm($0.name).count >= 4 }
    }

    // MARK: commits

    /// Commits newest first (`fromStart` = oldest first), up to `count`. gh → public API → local clone.
    public func commits(_ repo: Repo, count: Int = 10, fromStart: Bool = false) async -> [Commit]? {
        let n = max(1, min(count, 100))
        if !fromStart {
            let gh = await shell("gh api 'repos/\(repo.fullName)/commits?per_page=\(n)'", nil)
            if gh.code == 0, let list = Self.parseAPICommits(Data(gh.out.utf8)) { return list }
            if let data = await fetch(URL(string: "https://api.github.com/repos/\(repo.fullName)/commits?per_page=\(n)")!),
               let list = Self.parseAPICommits(data) { return list }
        }
        guard let path = repo.localPath else { return nil }
        let format = "%h%x1f%s%x1f%an%x1f%ad"
        let cmd = fromStart ? "git log --reverse --date=short --format='\(format)' | head -\(n)"
            : "git log -\(n) --date=short --format='\(format)'"
        let out = await shell(cmd, path)
        guard out.code == 0 else { return nil }
        return out.out.split(separator: "\n").compactMap { line in
            let p = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            return p.count >= 4 ? Commit(sha: p[0], message: p[1], author: p[2], date: p[3]) : nil
        }
    }

    static func parseAPICommits(_ data: Data) -> [Commit]? {
        guard let list = (try? JSONDecoder().decode(JSONValue.self, from: data))?.arrayValue else { return nil }
        return list.compactMap { c in
            guard let sha = c["sha"]?.stringValue else { return nil }
            let message = c["commit"]?["message"]?.stringValue?.split(separator: "\n").first.map(String.init) ?? ""
            return Commit(sha: String(sha.prefix(7)), message: message, author: c["commit"]?["author"]?["name"]?.stringValue ?? "",
                          date: String((c["commit"]?["author"]?["date"]?.stringValue ?? "").prefix(10)))
        }
    }

    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Plain GET with a short timeout; nil on any error or non-200.
    public static let httpGet: Fetch = { url in
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Nument", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}

/// Reads a clone's `origin` URL straight from `.git/config` (no process).
public enum GitRemote {
    public static func origin(ofRepoAt path: String) -> String? {
        guard let text = try? String(contentsOfFile: path + "/.git/config", encoding: .utf8) else { return nil }
        return parseOrigin(text)
    }

    static func parseOrigin(_ config: String) -> String? {
        var inOrigin = false
        for raw in config.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inOrigin = line == "[remote \"origin\"]"; continue }
            if inOrigin, line.hasPrefix("url") , let eq = line.firstIndex(of: "=") {
                return line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}
