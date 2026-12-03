import NiruxCore
import Testing

struct NewProjectTests {
    @Test func gitHubLinksReadFromEveryFormAUserPastes() {
        let forms = [
            "https://github.com/Owner-1/My.Repo",
            "  https://github.com/Owner-1/My.Repo.git\n",
            "http://www.github.com/Owner-1/My.Repo/tree/main/Sources?tab=readme#top",
            "https://github.com/Owner-1/My.Repo/pull/12",
            "github.com/Owner-1/My.Repo",
            "git@github.com:Owner-1/My.Repo.git",
            "ssh://git@github.com/Owner-1/My.Repo.git",
            "Owner-1/My.Repo",
        ]
        for form in forms {
            let link = NewProject.GitHubLink(form)
            #expect(link?.ownerAndName == "Owner-1/My.Repo", "\(form)")
        }
        #expect(NewProject.GitHubLink("Owner/repo")?.cloneURL == "https://github.com/Owner/repo.git")
        #expect(NewProject.GitHubLink("Owner/repo")?.folderName == "repo")
        #expect(NewProject.GitHubLink("acme/.github")?.folderName == "acme.github", "not a hidden folder")
        #expect(NewProject.GitHubLink("https://github.com/jdoe_acme/tool")?.ownerAndName == "jdoe_acme/tool", "a managed user")
        // Dropped text names a repository only with github.com in it.
        #expect(NewProject.GitHubLink("feat/parser", ownerAndNameAlone: false) == nil)
        #expect(NewProject.GitHubLink("github.com/acme/parser", ownerAndNameAlone: false)?.ownerAndName == "acme/parser")
    }

    @Test func otherTextIsNoGitHubLink() {
        let others = [
            "", "https://gitlab.com/owner/repo", "https://github.com/owner", "https://github.com/",
            "/Users/me/repo", "~/repo", "owner/repo/extra", "https://notgithub.com/owner/repo",
            "owner/..", "owner name/repo", "https://github.com/owner/re po", "fix the parser", "-owner/repo",
            "https://github.com/orgs/acme/repositories", "https://github.com/settings/profile", "https://github.com/issues/assigned",
        ]
        for text in others { #expect(NewProject.GitHubLink(text) == nil, "\(text)") }
    }

    @Test func projectNamesMakeOneVisibleFolder() {
        #expect(NewProject.folderName("  My App ") == "My App")
        for name in ["", "   ", ".hidden", "a/b", "a:b", "two\nlines", String(repeating: "x", count: 256)] {
            #expect(NewProject.folderName(name) == nil, "\(name)")
        }
    }

    @Test func cloneFailuresSayWhy() throws {
        let link = try #require(NewProject.GitHubLink("owner/repo"))
        let anonymous = "Cloning into 'repo'...\nfatal: could not read Username for 'https://github.com': terminal prompts disabled"
        #expect(NewProject.CloneFailure(output: anonymous) == .noAccess)
        #expect(NewProject.CloneFailure(output: "remote: Repository not found.\nfatal: repository 'x' not found") == .noAccess)
        #expect(NewProject.CloneFailure(output: "GraphQL: Could not resolve to a Repository with the name 'owner/repo'.") == .noAccess)
        #expect(NewProject.CloneFailure(output: "To get started with GitHub CLI, please run:  gh auth login") == .signedOut)
        let offline = "fatal: unable to access 'https://github.com/owner/repo.git/': Could not resolve host: github.com"
        #expect(NewProject.CloneFailure(output: offline) == .unreachable)
        let overSSH = "git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository."
        #expect(NewProject.CloneFailure(output: overSSH) == .noAccess)
        let port22 = "ssh: connect to host github.com port 22: Connection refused\nfatal: Could not read from remote repository."
        #expect(NewProject.CloneFailure(output: port22) == .unreachable)
        let tooManyKeys = "Received disconnect from 140.82.121.4 port 22:2: Too many authentication failures\n"
            + "Connection closed by 140.82.121.4 port 22\nfatal: Could not read from remote repository."
        #expect(NewProject.CloneFailure(output: tooManyKeys) == .noAccess)
        #expect(NewProject.CloneFailure(output: "Host key verification failed.\nfatal: Could not read from remote repository.") == .noAccess)
        let disk = "Cloning into 'repo'...\nerror: unable to write file x: No space left on device\nfatal: cannot create directory"
        #expect(NewProject.CloneFailure(output: disk) == .other("cannot create directory"))

        #expect(NewProject.CloneFailure.noAccess.message(cloning: link, hasGitHubCLI: false).contains("needs the GitHub CLI (gh)"))
        #expect(NewProject.CloneFailure.noAccess.message(cloning: link, hasGitHubCLI: true)
            == "owner/repo isn’t on GitHub, or gh’s account can’t read it.")
        #expect(NewProject.CloneFailure.other("").message(cloning: link, hasGitHubCLI: true) == "Cloning owner/repo failed.")
    }
}
