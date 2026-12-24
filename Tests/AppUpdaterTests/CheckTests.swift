import Foundation
import Testing
@testable import AppUpdater

/// Answers GitHub's API from memory, one answer per repository, after a moment.
final class StubGitHub: URLProtocol {
    enum Answer { case release(String), status(Int), offline }
    /// The Authorization header of each request answered, by path.
    nonisolated(unsafe) private static var authorizations: [String: String] = [:]
    static func authorization(for repository: String) -> String? {
        lock.withLock { authorizations["/repos/\(repository)/releases/latest"] }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: Answer] = [:]

    static func set(_ answer: Answer, for repository: String) {
        URLProtocol.registerClass(StubGitHub.self)
        lock.withLock { answers["/repos/\(repository)/releases/latest"] = answer }
    }

    private static func answer(for request: URLRequest) -> Answer? {
        lock.withLock { answers[request.url?.path ?? ""] }
    }

    override class func canInit(with request: URLRequest) -> Bool { answer(for: request) != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.lock.withLock { Self.authorizations[request.url!.path] = request.value(forHTTPHeaderField: "Authorization") }
        Thread.sleep(forTimeInterval: 0.15)
        switch Self.answer(for: request) {
        case .release(let version): respond(200, """
            {"tag_name": "v\(version)", "html_url": "https://example.com", "body": "", "assets": [{"name": "App.zip",
             "url": "https://api.github.com/repos/o/r/releases/assets/7",
             "browser_download_url": "https://example.com/App.zip", "digest": "sha256:0", "size": 1}]}
            """)
        case .status(let code): respond(code, "{}")
        case .offline, nil: client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    private func respond(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite struct CheckTests {
    private let repository = "tests/\(UUID().uuidString)"
    private let defaults = UserDefaults(suiteName: "app-updater-tests-\(UUID().uuidString)")!

    private func updater(_ answer: StubGitHub.Answer) -> AppUpdater {
        StubGitHub.set(answer, for: repository)
        return AppUpdater(configuration: .init(feedRepository: repository, assetName: "App.zip", checksInBackground: false, userDefaults: defaults))
    }

    /// Runs the daily check and, while it is under way, Check for Updates… from the menu.
    private func dailyCheckJoinedByUser(_ updater: AppUpdater) async {
        async let daily = updater.check(quietly: true)
        while updater.state != .checking { await Task.yield() }
        updater.startCheck()
        _ = await daily
    }

    /// The window reads `state` as soon as it opens; if that were still the last check's answer, it would
    /// say "You’re up to date!" while the new check was finding an update.
    @Test func startingACheckLeavesNoOldAnswerBehind() {
        let updater = updater(.status(404))
        updater.startCheck()
        #expect(updater.state == .checking)
    }

    @Test func dailyCheckStaysQuiet() async {
        defaults.set("99999.0", forKey: "skippedUpdateVersion")
        let skipped = updater(.release("99999.0"))
        #expect(await skipped.check(quietly: true) == nil)
        #expect(skipped.state == .upToDate)
        let offline = updater(.offline)
        #expect(await offline.check(quietly: true) == nil)
        #expect(offline.state == .idle)
    }

    @Test func joiningTheDailyCheckOffersASkippedVersion() async {
        defaults.set("99999.0", forKey: "skippedUpdateVersion")
        let updater = updater(.release("99999.0"))
        await dailyCheckJoinedByUser(updater)
        guard case .available = updater.state else { Issue.record("state is \(updater.state)"); return }
    }

    @Test func theDailyCheckIsDueADayAfterGitHubLastAnswered() {
        let now = Date()
        #expect(AppUpdater.isCheckDue(last: nil, now: now))
        #expect(!AppUpdater.isCheckDue(last: now.addingTimeInterval(-23 * 3600), now: now))
        #expect(AppUpdater.isCheckDue(last: now.addingTimeInterval(-24 * 3600), now: now))
        #expect(AppUpdater.isCheckDue(last: now.addingTimeInterval(3600), now: now))
    }

    @Test func aFailedRecheckKeepsTheOffer() async {
        let updater = updater(.release("99999.0"))
        await updater.check()
        StubGitHub.set(.offline, for: repository)
        await updater.check()
        guard case .available = updater.state else { Issue.record("state is \(updater.state)"); return }
    }

    /// Otherwise the window stays on "Checking for updates…" for good.
    @Test func joiningTheDailyCheckReportsItsFailure() async {
        let updater = updater(.offline)
        await dailyCheckJoinedByUser(updater)
        guard case .failed = updater.state else { Issue.record("state is \(updater.state)"); return }
    }
}
