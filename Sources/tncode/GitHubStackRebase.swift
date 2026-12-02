import Foundation

extension GitHubReader {
    func rebaseStack(_ stack: GitHubPullRequestStack) async throws {
        let layers = stack.rebaseLayers
        let selections = layers.map { layer in
            """
            layer\(layer.number): pullRequest(number: \(layer.number)) {
              number state headRefOid headRefName maintainerCanModify
              headRepository { nameWithOwner viewerPermission }
            }
            """
        }
        let query = """
        query StackBranchAccess($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) {
            \(selections.joined(separator: "\n"))
          }
        }
        """
        let (owner, name) = stack.repositoryParts
        let response: StackBranchAccessResponse = try await stackGraphQL(query, ["-f", "owner=\(owner)", "-f", "name=\(name)"])
        let targets: [GitHubStackRebase.Target] = try layers.map { layer in
            guard let source = response.repository?["layer\(layer.number)"] ?? nil, let head = source.headRepository,
                  let repository = head.repository,
                  source.maintainerCanModify || Self.canWriteStackBranch(head.viewerPermission) else {
                throw GitHubStackError.branchAccess
            }
            guard source.number == layer.number, source.state == "OPEN", source.headRefName == layer.headBranch,
                  let oid = layer.headOID, oid == source.headRefOid.lowercased() else {
                throw GitHubStackError.changed
            }
            return GitHubStackRebase.Target(number: layer.number, repository: repository, branch: layer.headBranch, head: oid)
        }
        let output = try await capture(["auth", "token", "--hostname", "github.com"], for: .pullRequests, outputLimit: 4096)
        let token = String(decoding: output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.truncated, !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ReadError.authentication
        }
        let base = GitHubStackRebase.Branch(repository: stack.reference.repository, name: stack.base)
        let mergedHead = stack.layers.dropLast(layers.count).last?.headOID
        try await GitHubStackRebase(base: base, targets: targets, mergedHead: mergedHead)
            .run(authorization: "Authorization: Basic " + Data("x-access-token:\(token)".utf8).base64EncodedString())
    }
}

private struct StackBranchAccessResponse: Decodable {
    struct PullRequest: Decodable {
        struct HeadRepository: Decodable {
            let nameWithOwner: String
            let viewerPermission: String?

            var repository: GitHubRepository? {
                let parts = nameWithOwner.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                return GitHubRepository(owner: parts[0], name: parts[1])
            }
        }

        let number: Int
        let state: String
        let headRefOid: String
        let headRefName: String
        let maintainerCanModify: Bool
        let headRepository: HeadRepository?
    }

    let repository: [String: PullRequest?]?
}

struct GitHubStackRebase {
    struct Branch: Hashable {
        let repository: GitHubRepository
        let name: String

        var ref: String { "refs/heads/\(name)" }
    }

    struct Target {
        let number: Int
        let repository: GitHubRepository
        let branch: String
        let head: String

        var source: Branch { Branch(repository: repository, name: branch) }
        var fetchedRef: String { "refs/tncode/stack/layer-\(number)" }
    }

    let base: Branch
    let targets: [Target]
    let mergedHead: String?

    func run(
        authorization: String? = nil,
        remoteURL: (GitHubRepository) -> String = { "https://\($0.cliName).git" }
    ) async throws {
        guard let first = targets.first else { throw GitHubStackError.unavailable }
        let branches = [base] + targets.map(\.source)
        guard Set(branches).count == branches.count, Set(targets.map(\.number)).count == targets.count,
              targets.allSatisfy({ GitHubPullRequestStack.Layer.isOID($0.head) }),
              mergedHead.map(GitHubPullRequestStack.Layer.isOID) ?? true,
              branches.allSatisfy({ !$0.name.isEmpty && !$0.name.utf8.contains(0) }) else {
            throw GitHubStackError.changed
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-stack-\(UUID())")
        var updatedCount = 0
        var currentNumber = first.number
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let git = RebaseGit(directory: directory, authorization: authorization)
            for branch in branches {
                guard try await git.run(["check-ref-format", branch.ref]).status == 0 else {
                    throw GitHubStackError.changed
                }
            }
            try await git.output(["init", "--quiet", "--template="])
            let baseRef = "refs/tncode/stack/base"
            try await git.fetch(base, from: remoteURL(base.repository), to: baseRef)
            for target in targets {
                currentNumber = target.number
                try await git.fetch(target.source, from: remoteURL(target.repository), to: target.fetchedRef)
                guard try await git.output(["rev-parse", "--verify", target.fetchedRef]) == target.head else {
                    throw GitHubStackError.changed
                }
            }
            currentNumber = first.number
            var parentNew = try await git.output(["rev-parse", "--verify", baseRef])
            var parentOld: String
            if let mergedHead, try await git.isAncestor(mergedHead, of: first.head) {
                parentOld = mergedHead
            } else {
                parentOld = try await git.output(["merge-base", parentNew, first.head])
            }
            for target in targets {
                currentNumber = target.number
                try await git.output(["checkout", "--quiet", "--detach", target.head])
                try await git.output(["rebase", "--quiet", "--onto", parentNew, parentOld])
                let head = try await git.output(["rev-parse", "--verify", "HEAD"])
                if head != target.head {
                    let ref = target.source.ref
                    try await git.output(["push", "--quiet", "--force-with-lease=\(ref):\(target.head)",
                                          remoteURL(target.repository), "\(head):\(ref)"])
                    updatedCount += 1
                }
                parentOld = target.head
                parentNew = head
            }
        } catch let error as GitHubStackError {
            throw error
        } catch {
            throw GitHubStackError.rebaseStopped(number: currentNumber, updated: updatedCount)
        }
    }
}

private struct RebaseGit {
    let directory: URL
    let authorization: String?

    func fetch(_ branch: GitHubStackRebase.Branch, from remote: String, to destination: String) async throws {
        try await output(["fetch", "--quiet", "--no-tags", "--no-recurse-submodules", remote, "+\(branch.ref):\(destination)"])
    }

    func isAncestor(_ oid: String, of head: String) async throws -> Bool {
        let result = try await run(["merge-base", "--is-ancestor", oid, head])
        guard result.exitedNormally, result.status == 0 || result.status == 1 else { throw Failure() }
        return result.status == 0
    }

    @discardableResult
    func output(_ arguments: [String]) async throws -> String {
        let result = try await run(arguments)
        guard result.exitedNormally, result.status == 0, !result.output.truncated else { throw Failure() }
        return String(decoding: result.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func run(_ arguments: [String]) async throws -> WorkspaceCommand.Capture {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = directory
        process.arguments = ["-c", "http.followRedirects=false", "-c", "user.name=tncode", "-c", "user.email=noreply@tncode.local"]
            + arguments
        var environment = [
            "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_EDITOR": "true",
        ]
        if let authorization {
            // Keep the CLI credential out of the URL, arguments and .git/config.
            environment["GIT_CONFIG_COUNT"] = "1"
            environment["GIT_CONFIG_KEY_0"] = "http.https://github.com/.extraHeader"
            environment["GIT_CONFIG_VALUE_0"] = authorization
        }
        process.environment = environment
        return try await WorkspaceCommand.capture(process, outputLimit: 8192, timeout: .seconds(120),
                                                  cancelOnTaskCancellation: true)
    }

    private struct Failure: Error {}
}
