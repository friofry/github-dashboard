import Foundation

/// Links into CodePanel, the Manager Panel app that draws a repository's architecture and marks what a change touched.
public enum CodePanelLink {
    /// `mp://code/<repository>?changed=pr:<number>`. CodePanel finds the repository by its folder name in its
    /// project roots (`~/dev`, `~/status` by default), so only the name goes in, without the owner.
    public static func url(for pullRequest: PullRequest) -> URL? {
        let full = pullRequest.repository.nameWithOwner
        let name = full.split(separator: "/").last.map(String.init) ?? full
        guard !name.isEmpty,
              let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/", "?", "#"]))
        else { return nil }
        return URL(string: "mp://code/\(encoded)?changed=pr:\(pullRequest.number)")
    }
}
