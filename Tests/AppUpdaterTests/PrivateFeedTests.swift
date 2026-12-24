import Foundation
import Testing
@testable import AppUpdater

/// A private repository, read with the user's own token.
@MainActor
@Suite struct PrivateFeedTests {
    private let repository = "tests/\(UUID().uuidString)"

    private func updater(_ answer: StubGitHub.Answer, token: String?) -> AppUpdater {
        StubGitHub.set(answer, for: repository)
        return AppUpdater(configuration: .init(
            feedRepository: repository, assetName: "App.zip", checksInBackground: false,
            userDefaults: UserDefaults(suiteName: "app-updater-tests-\(UUID().uuidString)")!, accessToken: { token }))
    }

    @Test func theTokenGoesWithTheCheckAndTheAssetComesFromTheAPI() async {
        let release = await updater(.release("99999.0"), token: "secret").check()
        #expect(StubGitHub.authorization(for: repository) == "Bearer secret")
        #expect(release?.downloadURL.absoluteString == "https://api.github.com/repos/o/r/releases/assets/7")
    }

    @Test func withoutATokenItSaysSo() async {
        let updater = updater(.release("99999.0"), token: nil)
        #expect(await updater.check() == nil)
        #expect(updater.state == .failed("Updates need a GitHub access token."))
    }

    /// A public feed's 404 means "no release yet"; a private one's can be a token without access, which must not read as
    /// "You're up to date".
    @Test(arguments: [401, 403, 404]) func aRefusedTokenIsNotUpToDate(status: Int) async {
        let updater = updater(.status(status), token: "secret")
        #expect(await updater.check() == nil)
        guard case .failed = updater.state else { Issue.record("\(updater.state)"); return }
    }

    @Test func theTokenGoesNowhereButGitHubsAPI() {
        func authorization(_ url: String) -> String? {
            AppUpdater.request(URL(string: url)!, accept: "*/*", token: "secret").value(forHTTPHeaderField: "Authorization")
        }
        #expect(authorization("https://api.github.com/repos/o/r/releases/assets/7") == "Bearer secret")
        for other in ["http://api.github.com/x", "https://github.com/x", "https://api.github.com.example.com/x"] {
            #expect(authorization(other) == nil)
        }
    }

    @Test func aRedirectToStorageLosesTheToken() {
        var request = URLRequest(url: URL(string: "https://release-assets.githubusercontent.com/x?sig=1")!)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        #expect(TokenStaysHome.redirected(request).value(forHTTPHeaderField: "Authorization") == nil)
    }
}
