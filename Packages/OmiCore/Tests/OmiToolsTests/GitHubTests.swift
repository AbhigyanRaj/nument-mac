import Foundation
import Testing
@testable import OmiTools

@Suite struct GitHubTests {
    @Test(arguments: [
        ("https://github.com/AbhigyanRaj/nument-mac.git", "AbhigyanRaj/nument-mac"),
        ("git@github.com:AbhigyanRaj/Voicely.git", "AbhigyanRaj/Voicely"),
        ("https://github.com/ET-AI-Team/AI-Studio", "ET-AI-Team/AI-Studio"),
    ])
    func remotes(_ remote: String, _ name: String) { #expect(GitHubTools.fullName(fromRemote: remote) == name) }

    @Test func otherHostsAreIgnored() { #expect(GitHubTools.fullName(fromRemote: "https://gitlab.com/a/b.git") == nil) }

    @Test func spokenNamesMatchRepos() {
        let repos = ["AbhigyanRaj/nument-mac", "AbhigyanRaj/nument-platform", "AbhigyanRaj/Voicely", "AbhigyanRaj/wup"].map { GitHubTools.Repo(fullName: $0) }
        #expect(GitHubTools.match("nument mac", in: repos)?.name == "nument-mac")
        #expect(GitHubTools.match("project voicely", in: repos)?.name == "Voicely")
        #expect(GitHubTools.match("Nument platform repo", in: repos)?.name == "nument-platform")
        #expect(GitHubTools.match("AbhigyanRaj/wup", in: repos)?.name == "wup")
        #expect(GitHubTools.match("photoshop", in: repos) == nil)
    }

    @Test func originComesFromGitConfig() {
        let config = "[core]\n\tbare = false\n[remote \"upstream\"]\n\turl = https://github.com/x/y.git\n[remote \"origin\"]\n\turl = git@github.com:AbhigyanRaj/wup.git\n"
        #expect(GitRemote.parseOrigin(config) == "git@github.com:AbhigyanRaj/wup.git")
    }

    @Test func commitsUseTheAPIWhenGhIsSignedOut() async {
        let api = #"[{"sha":"aaaaaaa111","commit":{"message":"Fix mic\n\nbody","author":{"name":"Abhigyan","date":"2026-12-01T10:00:00Z"}}},"#
            + #"{"sha":"bbbbbbb222","commit":{"message":"README","author":{"name":"Abhigyan","date":"2026-11-30T09:00:00Z"}}}]"#
        let gh = GitHubTools(shell: { _, _ in (1, "") }, fetch: { _ in Data(api.utf8) }, localRepos: { [] })
        let commits = await gh.commits(.init(fullName: "AbhigyanRaj/nument-mac"), count: 2)
        #expect(commits?.map(\.message) == ["Fix mic", "README"])
        #expect(commits?.first?.sha == "aaaaaaa" && commits?.first?.date == "2026-12-01")
    }

    @Test func fromStartReadsTheLocalClone() async {
        let gh = GitHubTools(shell: { cmd, cwd in
            #expect(cmd.contains("--reverse") && cwd == "/tmp/wup")
            return (0, "1111111\u{1f}Initial commit\u{1f}Abhigyan\u{1f}2025-01-02\n2222222\u{1f}Second\u{1f}Abhigyan\u{1f}2025-01-03\n")
        }, fetch: { _ in nil }, localRepos: { [] })
        let commits = await gh.commits(.init(fullName: "AbhigyanRaj/wup", localPath: "/tmp/wup"), count: 2, fromStart: true)
        #expect(commits?.first?.message == "Initial commit" && commits?.count == 2)
    }

    @Test func ownerIsTheMostCommonLocalOwner() async {
        let gh = GitHubTools(shell: { _, _ in (1, "") }, fetch: { _ in nil }, localRepos: {
            [("/a", "https://github.com/AbhigyanRaj/a.git"), ("/b", "git@github.com:AbhigyanRaj/b.git"), ("/c", "https://github.com/Other/c")]
        })
        #expect(await gh.owner() == "AbhigyanRaj")
    }
}
