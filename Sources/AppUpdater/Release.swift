import Foundation

extension AppUpdater {
    public struct Release: Equatable, Sendable {
        public let version: String
        public let notesURL: URL
        public let downloadURL: URL
        /// "sha256:…", as GitHub reports it for the asset.
        public let digest: String
        /// Download size in bytes, for "1.3 MB of 3.1 MB".
        public let size: Int64
        /// The release body, GitHub Markdown.
        public let notes: String
    }

    public enum State: Equatable, Sendable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, progress: Double)
        case ready(Release)
        case installing
        case failed(String)
    }

    struct UpdateError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    nonisolated static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

private struct GitHubRelease: Decodable {
    let tagName: String
    let htmlUrl: URL
    let body: String?
    let assets: [Asset]

    struct Asset: Decodable {
        let name: String
        let browserDownloadUrl: URL
        let digest: String?
        let size: Int64
    }
}

extension AppUpdater {
    /// Reads GitHub's `releases/latest` answer. The release must carry `assetName` with a SHA-256
    /// digest; the tag may start with "v".
    nonisolated static func parseRelease(_ data: Data, assetName: String) throws -> Release {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release: GitHubRelease
        do {
            release = try decoder.decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateError("The update feed isn't what was expected.")
        }
        guard let asset = release.assets.first(where: { $0.name == assetName }),
              let digest = asset.digest, digest.hasPrefix("sha256:")
        else { throw UpdateError("The latest release has no \(assetName).") }
        let version = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        return Release(version: version, notesURL: release.htmlUrl, downloadURL: asset.browserDownloadUrl,
                       digest: digest, size: asset.size, notes: release.body ?? "")
    }

    /// Numeric, component by component, so 1.10 is newer than 1.9 and 1.2 equals 1.2.0.
    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
