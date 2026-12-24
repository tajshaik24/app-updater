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
        /// The asset in the API: the only address a token can download a private repository's asset from.
        let url: URL?
        let digest: String?
        let size: Int64
    }
}

extension AppUpdater {
    /// Reads GitHub's `releases/latest` answer. The release must carry `assetName` with a SHA-256
    /// digest; the tag may start with "v".
    nonisolated static func parseRelease(_ data: Data, assetName: String, privately: Bool = false) throws -> Release {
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
        var download = asset.browserDownloadUrl
        if privately {
            guard let url = asset.url, isGitHubAPI(url) else { throw UpdateError("The update feed isn't what was expected.") }
            download = url
        }
        let version = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
        return Release(version: version, notesURL: release.htmlUrl, downloadURL: download,
                       digest: digest, size: asset.size, notes: release.body ?? "")
    }

    /// The one place the access token may go.
    nonisolated static func isGitHubAPI(_ url: URL) -> Bool { url.scheme == "https" && url.host == "api.github.com" }

    /// A request to GitHub, signed with the token only when it goes to GitHub's API.
    nonisolated static func request(_ url: URL, accept: String, token: String?) -> URLRequest {
        // GitHub lets its answer be cached for a minute, which would hide a release just published.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let token, isGitHubAPI(url) { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// Why a private feed refused, or nil. GitHub says 404 for a repository the token can't read.
    nonisolated static func accessProblem(status: Int) -> String? {
        switch status {
        case 401: "GitHub didn't accept the access token. It may have expired."
        case 403: "GitHub refused the access token."
        case 404: "The access token can't read the releases, or there are none yet."
        default: nil
        }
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

/// GitHub answers a private asset with a redirect to a signed address on its storage servers, which need no token and
/// must not get it (they also refuse a request that carries both).
final class TokenStaysHome: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.redirected(request))
    }

    static func redirected(_ request: URLRequest) -> URLRequest {
        guard let url = request.url, !AppUpdater.isGitHubAPI(url) else { return request }
        var request = request
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        return request
    }
}
