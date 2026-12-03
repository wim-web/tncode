import Darwin
import Foundation

struct GitHubRepository: Hashable, Sendable {
    let slug: String

    var cliName: String { "github.com/" + slug }

    init?(owner: Substring, name: Substring) {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard [owner, name].allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
        }) else { return nil }
        slug = "\(owner)/\(name)".lowercased()
    }

    init?(nameWithOwner: String) {
        let parts = nameWithOwner.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        self.init(owner: parts[0], name: parts[1])
    }

    static func webPath(in url: String) -> String? {
        guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com", components.port == nil,
              components.user == nil, components.password == nil else { return nil }
        return components.percentEncodedPath
    }

    static func remotePath(_ remote: String, hosts: Set<String>) -> String? {
        if let ssh = remote.wholeMatch(of: #/(?i:git)@([^:\/]+):(.+)/#), hosts.contains(ssh.1.lowercased()) {
            return String(ssh.2)
        }
        guard let url = URLComponents(string: remote),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              (hosts.contains(host) && ["https", "http", "ssh", "git"].contains(scheme))
                || (scheme == "ssh" && host == "ssh.github.com" && hosts.contains("github.com")) else { return nil }
        return url.path
    }

    init?(remotePath path: String) {
        let parts = path.split(separator: "/")
        guard parts.count == 2 else { return nil }
        let name = parts[1].lowercased().hasSuffix(".git") ? parts[1].dropLast(4) : parts[1]
        self.init(owner: parts[0], name: name)
    }
}

struct GitHubPullRequestReference: Codable, Hashable, Sendable {
    let repository: GitHubRepository
    let number: Int
    let url: URL

    init?(repository: GitHubRepository, number: Int) {
        guard number > 0, let url = URL(string: "https://\(repository.cliName)/pull/\(number)") else { return nil }
        self.repository = repository
        self.number = number
        self.url = url
    }

    init?(url: String) {
        guard let link = Self.webLink(url),
              link.subpath.wholeMatch(of: #/(?:\/(?:files|commits|checks))?\/?/#) != nil else { return nil }
        self = link.reference
    }

    static func webLink(_ url: String) -> (reference: Self, subpath: Substring)? {
        guard let path = GitHubRepository.webPath(in: url)?.wholeMatch(of: #/\/([^\/]+)\/([^\/]+)\/pull\/([0-9]+)((?:\/.*)?)/#),
              let repository = GitHubRepository(owner: path.1, name: path.2),
              let number = Int(path.3), let reference = Self(repository: repository, number: number) else { return nil }
        return (reference, path.4)
    }

    static func normalizedAnchor(in url: URL) -> String? {
        guard let fragment = url.fragment(percentEncoded: false)?.lowercased(), !fragment.isEmpty else { return nil }
        if let review = fragment.wholeMatch(of: #/(?:r|discussion-diff-)([0-9]+)(?:[lr][0-9]+(?:-[lr][0-9]+)?)?/#) {
            return "discussion_r\(review.1)"
        }
        return fragment
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let reference = Self(url: try value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid GitHub pull request URL")
        }
        self = reference
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(url.absoluteString)
    }
}

struct GitHubAuthor: Decodable, Sendable {
    let login: String
}

struct GitHubPullRequest: Decodable, Sendable {
    let number: Int
    let title: String
    let state: String
    let isDraft: Bool
    let author: GitHubAuthor?

    var stateLabel: String { GitHubItemState.label(state, isDraft: isDraft) }

    fileprivate static let fields = "number,title,state,isDraft,author"
}

struct GitHubPullRequestPreview: Decodable, Sendable {
    let pullRequest: GitHubPullRequest
    let url: String
    let createdAt: Date

    private enum CodingKeys: CodingKey { case url, createdAt }

    init(from decoder: Decoder) throws {
        pullRequest = try GitHubPullRequest(from: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        url = try fields.decode(String.self, forKey: .url)
        let timestamp = try fields.decode(String.self, forKey: .createdAt)
        guard let date = ISO8601DateFormatter().date(from: timestamp) else {
            throw DecodingError.dataCorruptedError(forKey: .createdAt, in: fields, debugDescription: "Invalid GitHub timestamp")
        }
        createdAt = date
    }
}

struct GitHubPullRequestDetails: Sendable {
    let pullRequest: GitHubPullRequest
    let reference: GitHubPullRequestReference
    let headRef: String
    let headOID: String
    let baseRef: String
    let body: String
    let checks: [GitHubCheck]
    var mergeability: String? = nil
    var headRepository: GitHubRepository? = nil
    var checksAvailable = true
    var mergedAt: Date? = nil
    var closedAt: Date? = nil
    var baseOID: String? = nil
    var changedFiles: Int? = nil
    var createdAt: Date? = nil
    var updatedAt: Date? = nil

    var url: URL { reference.url }
}

struct GitHubCheck: Decodable, Sendable {
    enum Phase: CaseIterable {
        case failed, actionRequired, pending, completed, unknown

        init(status: String) {
            switch status {
            case "FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "STARTUP_FAILURE", "STALE": self = .failed
            case "ACTION_REQUIRED": self = .actionRequired
            case "PENDING", "QUEUED", "IN_PROGRESS", "WAITING", "REQUESTED", "EXPECTED": self = .pending
            case "SUCCESS", "NEUTRAL", "SKIPPED", "COMPLETED": self = .completed
            default: self = .unknown
            }
        }
    }

    let name: String
    let workflowName: String?
    let status: String
    let url: URL?
    let actionsJob: GitHubActionsJob?

    var phase: Phase { Phase(status: status) }

    var hasFailureLog: Bool {
        phase == .failed || phase == .actionRequired
    }

    func logJob(in reference: GitHubPullRequestReference) -> GitHubActionsJob? {
        guard hasFailureLog, let actionsJob, actionsJob.repository == reference.repository else { return nil }
        return actionsJob
    }

    /// Display label for the check state ("IN_PROGRESS" → "In Progress" in English).
    var statusLabel: String { Self.statusLabel(status) }

    static func statusLabel(_ status: String) -> String {
        let fallback = status.replacingOccurrences(of: "_", with: " ").capitalized
        switch status {
        case "SUCCESS": return String(localized: "check.status.success", defaultValue: "\(fallback)")
        case "FAILURE": return String(localized: "check.status.failure", defaultValue: "\(fallback)")
        case "ERROR": return String(localized: "check.status.error", defaultValue: "\(fallback)")
        case "CANCELLED": return String(localized: "check.status.cancelled", defaultValue: "\(fallback)")
        case "TIMED_OUT": return String(localized: "check.status.timedOut", defaultValue: "\(fallback)")
        case "STARTUP_FAILURE": return String(localized: "check.status.startupFailure", defaultValue: "\(fallback)")
        case "ACTION_REQUIRED": return String(localized: "check.status.actionRequired", defaultValue: "\(fallback)")
        case "NEUTRAL": return String(localized: "check.status.neutral", defaultValue: "\(fallback)")
        case "SKIPPED": return String(localized: "check.status.skipped", defaultValue: "\(fallback)")
        case "STALE": return String(localized: "check.status.stale", defaultValue: "\(fallback)")
        case "PENDING": return String(localized: "check.status.pending", defaultValue: "\(fallback)")
        case "QUEUED": return String(localized: "check.status.queued", defaultValue: "\(fallback)")
        case "IN_PROGRESS": return String(localized: "check.status.inProgress", defaultValue: "\(fallback)")
        case "WAITING": return String(localized: "check.status.waiting", defaultValue: "\(fallback)")
        case "REQUESTED": return String(localized: "check.status.requested", defaultValue: "\(fallback)")
        case "EXPECTED": return String(localized: "check.status.expected", defaultValue: "\(fallback)")
        default: return fallback
        }
    }

    private enum CodingKeys: String, CodingKey {
        case name, workflowName, status, conclusion, detailsUrl
        case context, state, targetUrl
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        workflowName = try fields.decodeIfPresent(String.self, forKey: .workflowName)
        let link: String?
        let context = try fields.decodeIfPresent(String.self, forKey: .context)
        if let context {
            name = context
            status = try fields.decode(String.self, forKey: .state)
            link = try fields.decodeIfPresent(String.self, forKey: .targetUrl)
        } else {
            name = try fields.decode(String.self, forKey: .name)
            let phase = try fields.decode(String.self, forKey: .status)
            if phase == "COMPLETED", let conclusion = try fields.decodeIfPresent(String.self, forKey: .conclusion),
               !conclusion.isEmpty {
                status = conclusion
            } else {
                status = phase
            }
            link = try fields.decodeIfPresent(String.self, forKey: .detailsUrl)
        }
        if let link, let components = URLComponents(string: link),
           ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
           let host = components.host, !host.isEmpty,
           components.user == nil, components.password == nil {
            url = components.url
        } else {
            url = nil
        }
        actionsJob = context == nil ? url.flatMap(GitHubActionsJob.init(url:)) : nil
    }
}

struct GitHubActionsJob: Equatable, Sendable {
    let repository: GitHubRepository
    let runID: Int
    let jobID: Int

    var endpoint: String { "repos/\(repository.slug)/actions/jobs/\(jobID)" }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", components.host?.lowercased() == "github.com",
              components.port == nil, components.user == nil, components.password == nil,
              let path = components.percentEncodedPath.wholeMatch(of: #/\/([^\/]+)\/([^\/]+)\/actions\/runs\/([0-9]+)\/job\/([0-9]+)\/?/#),
              let repository = GitHubRepository(owner: path.1, name: path.2),
              let runID = Int(path.3), runID > 0, let jobID = Int(path.4), jobID > 0 else { return nil }
        self.repository = repository
        self.runID = runID
        self.jobID = jobID
    }
}

struct GitHubCheckLog: Sendable {
    static let lineLimit = 200
    static let byteLimit = 96 * 1024

    let text: String
    let truncated: Bool

    fileprivate init(output: WorkspaceCommand.Output, lineLimit: Int) {
        var log = String(decoding: output.bytes, as: UTF8.self)
        log = log.replacingOccurrences(
            of: #"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))|[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\x9F]"#,
            with: "",
            options: .regularExpression
        )
        var lines = log.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        if output.truncated, lines.count > 1 { lines.removeFirst() }
        text = lines.suffix(lineLimit).joined(separator: "\n")
        truncated = output.truncated || lines.count > lineLimit
    }
}

enum GitHubCheckLogError: LocalizedError {
    case unsupported, pending, unavailable, checkChanged

    var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "There is no GitHub Actions job log for this check in the pull request’s repository.")
        case .pending: String(localized: "This Actions job is still running or waiting to start.")
        case .unavailable: String(localized: "GitHub couldn’t provide this job’s log. It may have expired, the job may never have started, or your account may lack access.")
        case .checkChanged: String(localized: "This check no longer matches the pull request’s current head. Refresh the pull request and try again.")
        }
    }
}

struct GitHubReader: Sendable {
    enum RepositoryScope { case checkout, promptLink }

    let directory: String
    private let environment: [String: String]
    private let timeout: DispatchTimeInterval

    init(directory: String, environment: [String: String]? = nil, timeout: DispatchTimeInterval = .seconds(20)) {
        self.directory = directory
        self.timeout = timeout
        if let environment {
            self.environment = environment
        } else {
            var inherited = ProcessInfo.processInfo.environment
            let standardPaths = "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/bin:/bin"
            inherited["PATH"] = [inherited["PATH"], standardPaths].compactMap { $0 }.joined(separator: ":")
            self.environment = inherited
        }
    }

    func pullRequestDetails(for number: Int, in expectedRepository: GitHubRepository,
                            scope: RepositoryScope = .checkout) async throws -> GitHubPullRequestDetails {
        guard let reference = GitHubPullRequestReference(repository: expectedRepository, number: number) else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        _ = try await repository(matching: expectedRepository, scope: scope)
        let details = try await linkedPullRequestDetails(for: reference)
        _ = try await repository(matching: expectedRepository, scope: scope)
        return details
    }

    func linkedPullRequestDetails(for reference: GitHubPullRequestReference, includeMergeability: Bool = false)
        async throws -> GitHubPullRequestDetails {
        let fields = GitHubPullRequest.fields + ",headRefName,headRefOid,baseRefName,body,statusCheckRollup,url,headRepository,mergedAt,closedAt"
            + ",baseRefOid,changedFiles,createdAt,updatedAt"
            + (includeMergeability ? ",mergeable" : "")
        let response: DetailResponse = try await read(
            ["pr", "view", String(reference.number), "--json", fields, "--repo", reference.repository.cliName],
            for: .pullRequests
        )
        guard response.pullRequest.number == reference.number,
              GitHubPullRequestReference(url: response.url) == reference else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        return GitHubPullRequestDetails(
            pullRequest: response.pullRequest,
            reference: reference,
            headRef: response.headRefName,
            headOID: response.headRefOid,
            baseRef: response.baseRefName,
            body: response.body ?? "",
            checks: response.statusCheckRollup ?? [],
            mergeability: response.mergeable,
            headRepository: response.headRepository?.nameWithOwner.flatMap(GitHubRepository.init(nameWithOwner:)),
            checksAvailable: response.statusCheckRollup != nil,
            mergedAt: response.mergedAt,
            closedAt: response.closedAt,
            baseOID: response.baseRefOid,
            changedFiles: response.changedFiles,
            createdAt: response.createdAt,
            updatedAt: response.updatedAt
        )
    }

    func pullRequestPreview(for reference: GitHubPullRequestReference) async throws -> GitHubPullRequestPreview {
        _ = try await repository(matching: reference.repository)
        let response: GitHubPullRequestPreview = try await read(
            ["pr", "view", String(reference.number), "--json", GitHubPullRequest.fields + ",url,createdAt",
             "--repo", reference.repository.cliName],
            for: .pullRequests
        )
        guard response.pullRequest.number == reference.number,
              GitHubPullRequestReference(url: response.url) == reference else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        _ = try await repository(matching: reference.repository)
        return response
    }

    func pullRequestFiles(
        in details: GitHubPullRequestDetails, after previous: GitHubPullRequestFilePage? = nil
    ) async throws -> GitHubPullRequestFilePage {
        guard previous == nil || previous?.nextPage != nil else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        let reference = details.reference
        let checkout = try await fileCheckout(for: reference)
        let revision = try await fileRevision(for: reference)
        guard revision.head.sha == details.headOID, previous == nil || previous?.revision == revision else {
            throw GitHubPullRequestFilesError.revisionChanged
        }
        guard previous == nil || previous?.checkout == checkout else {
            throw GitHubPullRequestFilesError.checkoutChanged
        }

        let page = previous?.nextPage ?? 1
        let (files, nextPage) = try await pullRequestFilePage(for: reference, revision: revision, page: page)
        let result = GitHubPullRequestFilePage(files: files, revision: revision, checkout: checkout, nextPage: nextPage)
        try await verifyFileSnapshot(result, for: reference)
        return result
    }

    func pullRequestFilePage(
        for reference: GitHubPullRequestReference, revision: GitHubPullRequestFileRevision, page: Int
    ) async throws -> (files: [GitHubPullRequestFile], nextPage: Int?) {
        guard (1...GitHubPullRequestFilePage.fileLimit / GitHubPullRequestFilePage.pageSize).contains(page) else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        let firstIndex = (page - 1) * GitHubPullRequestFilePage.pageSize
        let remaining = min(revision.changedFiles, GitHubPullRequestFilePage.fileLimit) - firstIndex
        guard remaining >= 0, revision.number == reference.number,
              GitHubPullRequestReference(url: revision.htmlURL) == reference else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        let files: [GitHubPullRequestFile]
        if remaining == 0 {
            files = []
        } else {
            files = try await pullRequestFilesPage(for: reference, page: page)
            guard files.count <= min(remaining, GitHubPullRequestFilePage.pageSize),
                  files.allSatisfy({ !$0.path.isEmpty && $0.additions >= 0 && $0.deletions >= 0 }) else {
                throw ReadError.invalidResponse(.pullRequests)
            }
        }
        let nextPage = files.count == GitHubPullRequestFilePage.pageSize && remaining > files.count ? page + 1 : nil
        return (files, nextPage)
    }

    func validatePullRequestFiles(
        _ page: GitHubPullRequestFilePage, for reference: GitHubPullRequestReference
    ) async throws {
        guard try await fileCheckout(for: reference) == page.checkout else {
            throw GitHubPullRequestFilesError.checkoutChanged
        }
        try await verifyFileSnapshot(page, for: reference)
    }

    private func verifyFileSnapshot(
        _ page: GitHubPullRequestFilePage, for reference: GitHubPullRequestReference
    ) async throws {
        guard try await fileRevision(for: reference) == page.revision else {
            throw GitHubPullRequestFilesError.revisionChanged
        }
        guard try await fileCheckout(for: reference) == page.checkout else {
            throw GitHubPullRequestFilesError.checkoutChanged
        }
        try Task.checkCancellation()
    }

    func pullRequestFilesPage(for reference: GitHubPullRequestReference, page: Int) async throws -> [GitHubPullRequestFile] {
        try await read(
            ["api", "repos/\(reference.repository.slug)/pulls/\(reference.number)/files?per_page=\(GitHubPullRequestFilePage.pageSize)&page=\(page)",
             "--hostname", "github.com", "--method", "GET", "--jq", GitHubPullRequestFile.projection],
            for: .pullRequests
        )
    }

    func pullRequestRemoteCodeReader() -> GitHubReader {
        GitHubReader(directory: "/", environment: environment, timeout: timeout)
    }

    func fileRevision(for reference: GitHubPullRequestReference) async throws -> GitHubPullRequestFileRevision {
        let revision: GitHubPullRequestFileRevision = try await read(
            ["api", "repos/\(reference.repository.slug)/pulls/\(reference.number)", "--hostname", "github.com",
             "--method", "GET", "--jq", "{number, html_url, head: {sha: .head.sha}, base: {sha: .base.sha}, changed_files}"],
            for: .pullRequests
        )
        guard revision.number == reference.number, GitHubPullRequestReference(url: revision.htmlURL) == reference,
              !revision.head.sha.isEmpty, !revision.base.sha.isEmpty, revision.changedFiles >= 0 else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        return revision
    }

    private func fileCheckout(for reference: GitHubPullRequestReference) async throws -> GitHubPullRequestFileCheckout {
        _ = try await repository(matching: reference.repository)
        let git = GitWorkspace(path: directory)
        let (branch, head) = try await (git.currentBranch(), git.headObjectID())
        return GitHubPullRequestFileCheckout(directory: directory, branch: branch, head: head)
    }

    func checkLog(for check: GitHubCheck, in details: GitHubPullRequestDetails,
                  allowSuccessful: Bool = false, lineLimit: Int = GitHubCheckLog.lineLimit) async throws -> GitHubCheckLog {
        guard (allowSuccessful || check.hasFailureLog), let target = check.actionsJob, target.repository == details.reference.repository else {
            throw GitHubCheckLogError.unsupported
        }
        let log: GitHubCheckLog
        do {
            try await validateCompletedJob(target, headOID: details.headOID)
            // gh writes only to the capture pipe. GitHubCheckLog strips control sequences before display.
            let output = try await capture(
                ["api", target.endpoint + "/logs", "--hostname", "github.com", "--method", "GET", "--allow-escape-sequences"],
                for: .pullRequests, tailLimit: GitHubCheckLog.byteLimit
            )
            log = GitHubCheckLog(output: output, lineLimit: lineLimit)
        } catch ReadError.notFound, ReadError.gone, ReadError.readFailed {
            throw GitHubCheckLogError.unavailable
        }
        guard !log.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GitHubCheckLogError.unavailable
        }
        try await validateCurrentCheck(target, in: details) { allowSuccessful || $0.hasFailureLog }
        return log
    }

    func rerunCheck(_ check: GitHubCheck, in details: GitHubPullRequestDetails) async throws {
        guard check.phase == .failed, let target = check.logJob(in: details.reference) else {
            throw GitHubCheckLogError.unsupported
        }
        try await validateCompletedJob(target, headOID: details.headOID)
        try await validateCurrentCheck(target, in: details) { $0.phase == .failed }
        _ = try await capture(
            ["api", target.endpoint + "/rerun", "--hostname", "github.com", "--method", "POST"], for: .pullRequests
        )
    }

    private func validateCompletedJob(_ target: GitHubActionsJob, headOID: String) async throws {
        let job: ActionsJobResponse = try await read(
            ["api", target.endpoint, "--hostname", "github.com", "--method", "GET"], for: .pullRequests
        )
        guard job.id == target.jobID, job.runID == target.runID, job.headSHA == headOID,
              GitHubActionsJob(url: job.url) == target else {
            throw GitHubCheckLogError.checkChanged
        }
        guard job.status == "completed" else { throw GitHubCheckLogError.pending }
    }

    private func validateCurrentCheck(
        _ target: GitHubActionsJob, in details: GitHubPullRequestDetails, matching predicate: (GitHubCheck) -> Bool
    ) async throws {
        let current: CheckSnapshot = try await read(
            ["pr", "view", String(details.reference.number), "--json", "headRefOid,statusCheckRollup,url",
             "--repo", details.reference.repository.cliName], for: .pullRequests
        )
        guard GitHubPullRequestReference(url: current.url) == details.reference,
              current.headRefOid == details.headOID,
              current.statusCheckRollup?.contains(where: { $0.actionsJob == target && predicate($0) }) == true else {
            throw GitHubCheckLogError.checkChanged
        }
        try Task.checkCancellation()
    }

    func repository(matching expected: GitHubRepository? = nil, scope: RepositoryScope = .checkout) async throws -> GitHubRepository {
        let repository = try await checkoutRepository(scope: scope)
        try Task.checkCancellation()
        guard expected == nil || repository == expected else { throw ReadError.repositoryChanged }
        return repository
    }

    private func checkoutRepository(scope: RepositoryScope) async throws -> GitHubRepository {
        let hosts: Set<String> = scope == .promptLink ? ["github.com", "git.cafe", "staging.git.cafe"] : ["github.com"]
        try Task.checkCancellation()
        let git = GitWorkspace(path: directory)
        let remotes: [(name: String, url: String)]
        do {
            remotes = try await git.fetchRemotes()
        } catch {
            throw ReadError.checkoutUnavailable
        }
        var repositories: [GitHubRepository] = []
        for remote in remotes {
            var path = GitHubRepository.remotePath(remote.url, hosts: hosts)
            if path == nil, scope == .promptLink, let original = try await git.configuredFetchURL(for: remote.name) {
                path = GitHubRepository.remotePath(original, hosts: hosts)
            }
            guard let path, let repository = GitHubRepository(remotePath: path) else { continue }
            if remote.name == "origin" { return repository }
            if !repositories.contains(repository) {
                repositories.append(repository)
            }
        }
        guard let repository = repositories.first else { throw ReadError.noGitHubRemote }
        guard repositories.count == 1 else { throw ReadError.ambiguousRemote }
        return repository
    }

    func githubComToken() async throws -> String {
        let output = try await capture(["auth", "token", "--hostname", "github.com"], for: .pullRequests, outputLimit: 4096)
        let token = String(decoding: output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.truncated, !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ReadError.authentication
        }
        return token
    }

    func read<Value: Decodable>(
        _ arguments: [String], for kind: GitHubBrowseKind, outputLimit: Int = 2 * 1024 * 1024,
        reportCommandFailure: Bool = false, partialRead: GitHubPartialRead? = nil
    ) async throws -> Value {
        let output = try await capture(arguments, for: kind, outputLimit: outputLimit,
                                       reportCommandFailure: reportCommandFailure, partialRead: partialRead)
        guard !output.truncated else { throw ReadError.responseTooLarge }
        do {
            return try JSONDecoder().decode(Value.self, from: output.bytes)
        } catch {
            throw ReadError.invalidResponse(kind)
        }
    }

    func capture(
        _ arguments: [String], for kind: GitHubBrowseKind, tailLimit: Int? = nil,
        outputLimit: Int = 2 * 1024 * 1024,
        reportCommandFailure: Bool = false,
        partialRead: GitHubPartialRead? = nil,
        beforeLaunch: (@MainActor () throws -> Void)? = nil
    ) async throws -> WorkspaceCommand.Output {
        try Task.checkCancellation()
        let cli = (environment["PATH"] ?? "").split(separator: ":")
            .lazy.filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("gh") }
            .first {
                var isDirectory: ObjCBool = false
                let manager = FileManager.default
                return manager.fileExists(atPath: $0.path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue && manager.isExecutableFile(atPath: $0.path)
            }
        guard let cli else { throw ReadError.cliUnavailable }

        var childEnvironment = environment
        for key in ["GH_DEBUG", "GH_FORCE_TTY", "GH_REPO", "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_PREFIX"] {
            childEnvironment.removeValue(forKey: key)
        }
        childEnvironment["GH_HOST"] = "github.com"
        childEnvironment["GH_PROMPT_DISABLED"] = "1"
        childEnvironment["GH_NO_UPDATE_NOTIFIER"] = "1"
        childEnvironment["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        childEnvironment["GH_PAGER"] = "cat"
        childEnvironment["GIT_TERMINAL_PROMPT"] = "0"

        let process = Process()
        process.executableURL = cli
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.arguments = arguments
        process.environment = childEnvironment

        try await beforeLaunch?()
        let result: WorkspaceCommand.Capture
        do {
            result = try await WorkspaceCommand.capture(
                process, outputLimit: tailLimit ?? outputLimit, timeout: timeout,
                cancelOnTaskCancellation: true, keepOutputTail: tailLimit != nil
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ReadError.launchFailed
        }
        try Task.checkCancellation()
        guard result.exitedNormally else {
            throw result.status == SIGTERM ? ReadError.timedOut : ReadError.readFailed(kind)
        }
        guard result.status == 0 else {
            if let partialRead, !result.output.truncated, let data = partialRead.responseData(result.output.bytes) {
                return .init(bytes: data, truncated: false)
            }
            let stderr = result.errorMessage.lowercased()
            if tailLimit != nil, arguments.last == "--allow-escape-sequences",
               stderr.contains("unknown flag: --allow-escape-sequences") {
                return try await capture(Array(arguments.dropLast()), for: kind, tailLimit: tailLimit)
            }
            if result.status == 4 || stderr.contains("http 401") || stderr.contains("gh auth login") {
                throw ReadError.authentication
            }
            if stderr.contains("http 403") || stderr.contains("resource not accessible") {
                throw ReadError.accessDenied
            }
            if stderr.contains("http 404") || stderr.contains("could not resolve to") {
                throw ReadError.notFound(kind)
            }
            if stderr.contains("http 410") {
                throw ReadError.gone
            }
            if kind == .issues, beforeLaunch != nil, stderr.contains("http 422") || stderr.contains("http 400") {
                throw ReadError.issueValidation
            }
            if ["error connecting", "dial tcp", "network is unreachable", "timeout", "no such host"]
                .contains(where: stderr.contains) {
                throw ReadError.network
            }
            if reportCommandFailure, result.errorMessage.hasPrefix("gh: ") {
                let message = result.errorMessage.dropFirst(4).unicodeScalars.filter {
                    !CharacterSet.controlCharacters.contains($0) || $0 == "\n"
                }
                if !message.isEmpty {
                    throw ReadError.commandRejected(String(String.UnicodeScalarView(message).prefix(600)))
                }
            }
            throw ReadError.readFailed(kind)
        }
        return result.output
    }

    private struct ActionsJobResponse: Decodable {
        let id: Int
        let runID: Int
        let headSHA: String
        let url: URL
        let status: String

        private enum CodingKeys: String, CodingKey {
            case id, status
            case runID = "run_id"
            case headSHA = "head_sha"
            case url = "html_url"
        }
    }

    private struct CheckSnapshot: Decodable {
        let url: String
        let headRefOid: String
        let statusCheckRollup: [GitHubCheck]?
    }

    private struct DetailResponse: Decodable {
        struct Repository: Decodable {
            let nameWithOwner: String?
        }

        let pullRequest: GitHubPullRequest
        let headRefName: String
        let headRefOid: String
        let baseRefName: String
        let body: String?
        let statusCheckRollup: [GitHubCheck]?
        let url: String
        let mergeable: String?
        let headRepository: Repository?
        let mergedAt: Date?
        let closedAt: Date?
        let baseRefOid: String?
        let changedFiles: Int?
        let createdAt: Date?
        let updatedAt: Date?

        private enum CodingKeys: CodingKey {
            case headRefName, headRefOid, baseRefName, body, statusCheckRollup, url, mergeable, headRepository, mergedAt, closedAt
            case baseRefOid, changedFiles, createdAt, updatedAt
        }

        init(from decoder: Decoder) throws {
            pullRequest = try GitHubPullRequest(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            headRefName = try fields.decode(String.self, forKey: .headRefName)
            headRefOid = try fields.decode(String.self, forKey: .headRefOid)
            baseRefName = try fields.decode(String.self, forKey: .baseRefName)
            body = try fields.decodeIfPresent(String.self, forKey: .body)
            statusCheckRollup = try fields.decodeIfPresent([GitHubCheck].self, forKey: .statusCheckRollup)
            url = try fields.decode(String.self, forKey: .url)
            mergeable = try fields.decodeIfPresent(String.self, forKey: .mergeable)
            headRepository = try fields.decodeIfPresent(Repository.self, forKey: .headRepository)
            let timestamps = ISO8601DateFormatter()
            baseRefOid = try fields.decodeIfPresent(String.self, forKey: .baseRefOid)
            changedFiles = try fields.decodeIfPresent(Int.self, forKey: .changedFiles)
            createdAt = (try fields.decodeIfPresent(String.self, forKey: .createdAt)).flatMap { timestamps.date(from: $0) }
            updatedAt = (try fields.decodeIfPresent(String.self, forKey: .updatedAt)).flatMap { timestamps.date(from: $0) }
            mergedAt = (try? fields.decode(String.self, forKey: .mergedAt)).flatMap { timestamps.date(from: $0) }
            closedAt = (try? fields.decode(String.self, forKey: .closedAt)).flatMap { timestamps.date(from: $0) }
        }
    }

    enum ReadError: LocalizedError {
        case checkoutUnavailable, noGitHubRemote, ambiguousRemote, repositoryChanged
        case cliUnavailable, launchFailed, authentication, accessDenied, network, timedOut
        case notFound(GitHubBrowseKind), readFailed(GitHubBrowseKind), invalidResponse(GitHubBrowseKind)
        case responseTooLarge, invalidSearch, gone, issueValidation, commandRejected(String)

        var errorDescription: String? {
            switch self {
            case .commandRejected(let message): message
            case .checkoutUnavailable: String(localized: "Couldn’t read Git remotes from this checkout.")
            case .noGitHubRemote: String(localized: "This checkout has no github.com fetch remote.")
            case .ambiguousRemote: String(localized: "This checkout has multiple GitHub remotes and no GitHub origin.")
            case .repositoryChanged: String(localized: "The checkout’s GitHub repository changed. Refresh the list.")
            case .cliUnavailable: String(localized: "GitHub CLI (gh) is unavailable. Install it and make it available on the app’s PATH.")
            case .launchFailed: String(localized: "Couldn’t start GitHub CLI (gh) in this checkout.")
            case .authentication: String(localized: "Sign in with `gh auth login` in Terminal, then refresh.")
            case .accessDenied: String(localized: "GitHub denied access. Check your GitHub CLI account’s repository permissions.")
            case .notFound(let kind): String(localized: "GitHub couldn’t find the \(kind.itemName) or repository. Check access and refresh.")
            case .network: String(localized: "Couldn’t reach GitHub. Check your connection and refresh.")
            case .timedOut: String(localized: "The GitHub request timed out. Check your connection and refresh.")
            case .readFailed(let kind): String(localized: "Couldn’t read \(kind.itemName)s from GitHub. Check your GitHub CLI setup and refresh.")
            case .responseTooLarge: String(localized: "The GitHub response was too large to display.")
            case .invalidResponse(let kind): String(localized: "GitHub CLI returned an unreadable \(kind.itemName) response.")
            case .invalidSearch: String(localized: "Enter search words or a label such as label:bug. Use paired quotes around phrases and labels with spaces.")
            case .gone: String(localized: "GitHub no longer has this resource.")
            case .issueValidation: String(localized: "GitHub rejected the issue change. Review the text and try again.")
            }
        }
    }
}
