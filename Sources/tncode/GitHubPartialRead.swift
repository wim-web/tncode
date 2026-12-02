import Foundation

/// GitHub returns data and field errors in one response. gh exits nonzero even when the PR itself was read.
enum GitHubPartialRead {
    case requestedReviewer, baseComparison

    func responseData(_ bytes: Data) -> Data? {
        guard let envelope = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let data = envelope["data"] as? [String: Any],
              let errors = envelope["errors"] as? [[String: Any]], !errors.isEmpty,
              errors.allSatisfy(accepts) else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["data": data])
    }

    private func accepts(_ error: [String: Any]) -> Bool {
        guard let type = error["type"] as? String, let path = error["path"] as? [Any] else { return false }
        switch self {
        case .requestedReviewer:
            let tail = Array(path.suffix(4))
            return type == "FORBIDDEN" && tail.count == 4 && tail[0] as? String == "reviewRequests"
                && tail[1] as? String == "nodes" && tail[2] is Int && tail[3] as? String == "requestedReviewer"
        case .baseComparison:
            return type == "NOT_FOUND" && path as? [String] == ["repository", "pullRequest", "baseRef", "compare"]
        }
    }
}
